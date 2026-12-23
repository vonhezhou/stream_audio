#include <pulse/pulseaudio.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// 一个播放 isolate 独占一个事件循环。暂停及尚未收到压缩帧时仍订阅默认输出。
typedef struct {
  pa_mainloop *loop;
  pa_context *context;
  pa_stream *stream;
  pa_operation *drain, *refresh;
  char *device;
  uint32_t sink_index, server_cookie;
  pa_sample_spec sink_spec;
  unsigned server_queries;
  int opening, sink_pending, sink_dirty;
  int error, resume_pending;
  uint64_t written, returned, drained;
  pa_sample_spec spec;
} Output;

static void query_sink(Output *o);

// 压缩流首帧前还没有 moved 回调。默认端点可能在两次轮询间同名重建。
static void sink_info(pa_context *ctx, const pa_sink_info *info, int eol, void *data) {
  (void)ctx;
  Output *o = data;
  if (eol) {
    o->server_queries--;
    o->sink_pending = 0;
    if (eol < 0 || o->sink_index == PA_INVALID_INDEX) o->error = -2;
    if (o->sink_dirty && !o->error) query_sink(o);
    return;
  }
  if (!info) { o->error = -2; return; }
  if (o->sink_index == PA_INVALID_INDEX) {
    o->sink_index = info->index;
    o->sink_spec = info->sample_spec;
  } else if (o->sink_index != info->index) {
    o->error = -2;
  } else if (!pa_sample_spec_equal(&o->sink_spec, &info->sample_spec)) {
    // 空闲端点可能因本次开流切到请求的采样率。冻结时必须使用协商后的身份。
    if (o->opening && info->sample_spec.rate == o->spec.rate &&
        info->sample_spec.channels == o->sink_spec.channels &&
        info->sample_spec.format == o->sink_spec.format)
      o->sink_spec = info->sample_spec;
    else
      o->error = -2;
  }
}

static void query_sink(Output *o) {
  // 连续音量通知最多保留一条在途查询和一次复查，避免漏掉最后一次变更。
  if (o->sink_pending) {
    o->sink_dirty = 1;
    return;
  }
  pa_operation *op = pa_context_get_sink_info_by_name(o->context, o->device, sink_info, o);
  if (!op) { o->error = -1; return; }
  o->sink_pending = 1;
  o->sink_dirty = 0;
  o->server_queries++;
  pa_operation_unref(op);
}

static void server(pa_context *ctx, const pa_server_info *info, void *data) {
  (void)ctx;
  Output *o = data;
  o->server_queries--;
  if (!info || !info->default_sink_name) o->error = -2;
  else if (!o->device) {
    o->server_cookie = info->cookie;
    o->device = strdup(info->default_sink_name);
    if (!o->device) {
      o->error = -1;
      return;
    }
    query_sink(o);
  } else if (strcmp(info->default_sink_name, o->device)) o->error = -2;
}

static void changed(pa_context *ctx, pa_subscription_event_type_t type,
                    uint32_t index, void *data) {
  if ((type & PA_SUBSCRIPTION_EVENT_FACILITY_MASK) == PA_SUBSCRIPTION_EVENT_SINK) {
    Output *o = data;
    if (o->sink_index == PA_INVALID_INDEX || index != o->sink_index) return;
    pa_subscription_event_type_t event = type & PA_SUBSCRIPTION_EVENT_TYPE_MASK;
    if (event == PA_SUBSCRIPTION_EVENT_REMOVE) o->error = -2;
    // 音量、挂起和实际格式变化共用通知，须按端点信息区分。
    else if (event == PA_SUBSCRIPTION_EVENT_CHANGE) query_sink(o);
    return;
  }
  Output *o = data;
  pa_operation *op = pa_context_get_server_info(ctx, server, o);
  if (op) {
    o->server_queries++;
    pa_operation_unref(op);
  } else o->error = -1;
}

static void subscribed(pa_context *ctx, int ok, void *data) {
  if (ok) changed(ctx, PA_SUBSCRIPTION_EVENT_SERVER, 0, data);
  else ((Output *)data)->error = -1;
}

int sa_check(Output *o) {
  for (int i = 0; i < 16; i++) {
    int n = pa_mainloop_iterate(o->loop, 0, NULL);
    if (n < 0) return -1;
    if (!n) break;
  }
  if (!PA_CONTEXT_IS_GOOD(pa_context_get_state(o->context))) return -1;
  if (o->stream && !PA_STREAM_IS_GOOD(pa_stream_get_state(o->stream))) return -2;
  return o->error;
}

static void cancel_drain(Output *o) {
  if (o->drain) {
    pa_operation_cancel(o->drain);
    pa_operation_unref(o->drain);
    o->drain = NULL;
  }
}

void sa_disconnect(Output *o) {
  cancel_drain(o);
  if (o->refresh) {
    pa_operation_cancel(o->refresh);
    pa_operation_unref(o->refresh);
  }
  if (o->stream) {
    pa_stream_disconnect(o->stream);
    pa_stream_unref(o->stream);
  }
  if (o->context) {
    pa_context_disconnect(o->context);
    pa_context_unref(o->context);
  }
  if (o->loop) pa_mainloop_free(o->loop);
  free(o->device);
  free(o);
}

static int wait_ready(Output *o, int *remaining) {
  // 建连时等待，限制服务无响应对 stop/dispose 的影响。
  for (;;) {
    int status = sa_check(o);
    if (status) return status;
    if (!o->server_queries && o->sink_index != PA_INVALID_INDEX &&
        (!o->stream || pa_stream_get_state(o->stream) == PA_STREAM_READY)) return 0;
    if ((*remaining)-- == 0) return -1;
    nanosleep(&(struct timespec){0, 1000000}, NULL);
  }
}

static void state(pa_context *ctx, void *data) {
  if (pa_context_get_state(ctx) != PA_CONTEXT_READY) return;
  pa_context_set_subscribe_callback(ctx, changed, data);
  pa_operation *op = pa_context_subscribe(ctx,
      PA_SUBSCRIPTION_MASK_SERVER | PA_SUBSCRIPTION_MASK_SINK, subscribed, data);
  if (op) pa_operation_unref(op);
  else ((Output *)data)->error = -1;
}

Output *sa_connect(void) {
  Output *o = calloc(1, sizeof(*o));
  if (!o) return NULL;
  o->sink_index = PA_INVALID_INDEX;
  o->loop = pa_mainloop_new();
  if (!o->loop) goto fail;
  o->context = pa_context_new(pa_mainloop_get_api(o->loop), "stream_audio");
  if (!o->context) goto fail;
  pa_context_set_state_callback(o->context, state, o);
  int remaining = 2000;
  if (pa_context_connect(o->context, NULL, PA_CONTEXT_NOAUTOSPAWN, NULL) < 0 ||
      wait_ready(o, &remaining)) goto fail;
  return o;
fail:
  sa_disconnect(o);
  return NULL;
}

// 输出销毁与恢复之间没有订阅，重开时比较服务实例、端点及建连格式。
uint64_t sa_route_id(const Output *o) {
  return ((uint64_t)o->server_cookie << 32) | o->sink_index;
}

uint64_t sa_route_format(const Output *o) {
  return ((uint64_t)o->sink_spec.rate << 32) |
         ((uint64_t)o->sink_spec.channels << 16) | (uint16_t)o->sink_spec.format;
}

int sa_resample_target(const Output *o) {
  return o->sink_spec.rate == 44100 && o->sink_spec.channels == 2 &&
         o->sink_spec.format == PA_SAMPLE_S16LE;
}

static void moved(pa_stream *stream, void *data) {
  (void)stream;
  ((Output *)data)->error = -2;
}

static int play(Output *o, int rate, int channels, pa_usec_t target) {
  // 首帧可能很晚才到。先处理积压的移除通知，等默认端点复查返回，
  // 再创建服务端播放流。复查和开流共用等待预算。
  int remaining = 2000;
  int status = wait_ready(o, &remaining);
  if (status) return status;
  o->spec = (pa_sample_spec){PA_SAMPLE_S16LE, rate, channels};
  o->stream = pa_stream_new(o->context, "Playback", &o->spec, NULL);
  if (!o->stream) return -1;
  pa_stream_set_moved_callback(o->stream, moved, o);
  // prebuf 为零时服务端会持续补静音，短流无法可靠收到 drain。
  pa_buffer_attr attr = {UINT32_MAX, pa_usec_to_bytes(target, &o->spec),
                         1, UINT32_MAX, UINT32_MAX};
  if (pa_stream_connect_playback(o->stream, o->device, &attr,
      PA_STREAM_INTERPOLATE_TIMING | PA_STREAM_AUTO_TIMING_UPDATE |
      PA_STREAM_ADJUST_LATENCY, NULL, NULL) < 0) return -1;
  o->opening = 1;
  status = wait_ready(o, &remaining);
  if (!status && o->sink_spec.rate != o->spec.rate) {
    query_sink(o);
    status = wait_ready(o, &remaining);
  }
  o->opening = 0;
  return status;
}

int sa_play(Output *o, int rate, int channels) {
  return play(o, rate, channels, 40000);
}

int sa_play_short(Output *o, int rate, int channels) {
  // 短队列混排缩短服务目标，降低一次取帧耗尽队列的风险。
  // 仅覆盖已回采的 48 kHz 单声道，保留其他格式及客户端重采样的目标。
  return play(o, rate, channels, rate == 48000 && channels == 1 ? 5000 : 10000);
}

static void drained(pa_stream *stream, int ok, void *data) {
  (void)stream;
  Output *o = data;
  if (!ok) o->error = -1;
  else o->drained = o->written;
}

int sa_write(Output *o, const uint8_t *bytes, int size) {
  cancel_drain(o);
  if (pa_stream_write(o->stream, bytes, size, NULL, 0, PA_SEEK_RELATIVE) < 0)
    return -1;
  o->written += size;
  // write 只把数据交给客户端。立即非阻塞发送，避免等下一次进度轮询。
  // 播放容量仍由 sa_collect 按服务端时钟和排空回执归还。
  return sa_check(o);
}

// 插值可能在暂停之前就超过服务已读位置。限制容量归还，否则恢复窗口
// 已经覆盖了未播放的帧。仅在触及上限时异步补查，最多保留一次在途请求。
static void refresh_timing(Output *o) {
  if (pa_stream_is_corked(o->stream) == 0) {
    if (o->refresh && pa_operation_get_state(o->refresh) != PA_OPERATION_RUNNING) {
      pa_operation_unref(o->refresh);
      o->refresh = NULL;
    }
    if (!o->refresh) {
      o->refresh = pa_stream_update_timing_info(o->stream, NULL, NULL);
    }
  }
}

static uint64_t confirmed_limit(Output *o, uint64_t estimate) {
  const pa_timing_info *t = pa_stream_get_timing_info(o->stream);
  uint64_t limit = o->returned;
  if (t && !t->read_index_corrupt && t->read_index >= 0 &&
      (uint64_t)t->read_index <= o->written) {
    limit = (uint64_t)t->read_index;
  }
  if (estimate <= limit) return estimate;
  refresh_timing(o);
  return limit;
}

static int64_t monotonic_us(void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static int wait_route(Output *o, int64_t deadline) {
  for (;;) {
    int status = sa_check(o);
    if (status) return status;
    if (pa_stream_get_device_index(o->stream) != o->sink_index) return -2;
    if (!o->server_queries) return 0;
    if (monotonic_us() >= deadline) return -3;
    nanosleep(&(struct timespec){0, 1000000}, NULL);
  }
}

int sa_pause(Output *o, int paused);

int sa_collect(Output *o) {
  int status = sa_check(o);
  if (status) return status;
  // 全部归还后，迟到的 EOF 会把零增量直接当作完成。仅等待已有的设备查询，
  // 不发起新请求。有在途音频时仍由后续轮询处理，不阻塞连续补写。
  if (o->returned == o->written && o->server_queries) {
    status = wait_route(o, monotonic_us() + 250000);
    if (status) return status;
  }
  if (o->resume_pending) {
    // 先处理路由失效，再让原端点继续消费。显式暂停会取消待恢复状态。
    if (pa_stream_is_suspended(o->stream) == 1 || o->server_queries) return 0;
    status = sa_pause(o, 0);
    if (status || o->resume_pending) return status;
  }
  if (o->returned == o->written) return 0;
  if (!o->drain) {
    o->drain = pa_stream_drain(o->stream, drained, o);
    if (!o->drain) return -1;
  }
  // 已收到默认设备变化通知时，先等查询结果，避免跨过段末或提前完成。
  // 保留 drain 请求，下一轮事件循环继续处理，不在此处同步等待。
  if (o->server_queries) return 0;
  // 插值时钟只回收中间帧，最后一帧必须等服务端 drain 确认。
  uint64_t played = o->drained;
  pa_usec_t time;
  // drain 到达时服务端读位置仍可能落后，立即断开会截断最后一次写入。
  // 沿用异步时钟查询，不阻塞补写、暂停或取消。
  if (played == o->written) {
    const pa_timing_info *t = pa_stream_get_timing_info(o->stream);
    if (!t || t->write_index_corrupt || t->read_index_corrupt ||
        t->write_index < 0 || (uint64_t)t->write_index != o->written ||
        t->read_index < t->write_index) {
      refresh_timing(o);
      return 0;
    }
  } else {
    if (pa_stream_get_time(o->stream, &time) == 0) {
      uint64_t estimate = pa_usec_to_bytes(time, &o->spec);
      uint64_t limit = o->written - pa_frame_size(&o->spec);
      if (estimate > limit) estimate = limit;
      if (estimate > played) played = estimate;
    }
    // 追加后旧 drain 只覆盖中间帧，也必须受实际读位置约束。
    if (played > o->returned) played = confirmed_limit(o, played);
  }
  if (played <= o->returned) return 0;
  int bytes = played - o->returned;
  o->returned = played;
  return bytes;
}

static void control_done(pa_stream *stream, int ok, void *data) {
  (void)stream;
  Output *o = data;
  if (!ok && !o->error) o->error = -1;
}

// 控制和时钟刷新共用一个期限。回调只访问 Output，不持有栈上状态。
static int wait_control(Output *o, pa_operation *op, int64_t deadline) {
  if (!op) return -1;
  int status;
  for (;;) {
    status = sa_check(o);
    if (status) break;
    pa_operation_state_t state = pa_operation_get_state(op);
    if (state != PA_OPERATION_RUNNING) {
      if (state != PA_OPERATION_DONE) status = -1;
      break;
    }
    if (monotonic_us() >= deadline) {
      status = -3;
      break;
    }
    nanosleep(&(struct timespec){0, 1000000}, NULL);
  }
  if (pa_operation_get_state(op) == PA_OPERATION_RUNNING) pa_operation_cancel(op);
  pa_operation_unref(op);
  return status;
}

// 恢复播放或返回冻结游标前，先等默认设备查询和已有路由通知。
static int check_route(Output *o, int64_t deadline) {
  changed(o->context, PA_SUBSCRIPTION_EVENT_SERVER, 0, o);
  return wait_route(o, deadline);
}

// libpulse 不区分空闲和显式挂起。只用未写入任何帧的临时流唤醒空闲端点，
// 避免带有旧数据的流在恢复回执到达前被迁移并开始播放。
static int wake_idle(Output *o, int64_t deadline) {
  pa_stream *wake = pa_stream_new(o->context, "Wake", &o->spec, NULL);
  if (!wake) return -1;
  int status = pa_stream_connect_playback(wake, o->device, NULL,
                                          PA_STREAM_DONT_MOVE, NULL, NULL);
  while (!status) {
    status = sa_check(o);
    if (status) break;
    pa_stream_state_t state = pa_stream_get_state(wake);
    if (!PA_STREAM_IS_GOOD(state)) { status = -1; break; }
    if (state == PA_STREAM_READY) break;
    if (monotonic_us() >= deadline) { status = -3; break; }
    nanosleep(&(struct timespec){0, 1000000}, NULL);
  }
  if (pa_stream_disconnect(wake) < 0 && !status) status = -1;
  pa_stream_unref(wake);
  if (status) return status;
  return check_route(o, deadline);
}

int sa_pause(Output *o, int paused) {
  const int64_t deadline = monotonic_us() + 250000;
  if (!paused) {
    int status = check_route(o, deadline);
    if (status) return status;
    if (pa_stream_is_suspended(o->stream) == 1 && pa_stream_is_corked(o->stream) == 1) {
      status = wake_idle(o, deadline);
      if (status) return status;
      if (pa_stream_is_suspended(o->stream) == 1) {
        o->resume_pending = 1;
        return 0;
      }
    }
  }
  int status = wait_control(o, pa_stream_cork(o->stream, paused, control_done, o),
                            deadline);
  if (status) return status;
  o->resume_pending = 0;
  if (!paused) {
    // 复核之后仍可能发生新的挂起。恢复回执时再次检查。
    if (pa_stream_is_suspended(o->stream) != 1) return 0;
    status = wait_control(o, pa_stream_cork(o->stream, 1, control_done, o),
                          deadline);
    if (!status) o->resume_pending = 1;
    return status;
  }
  // 冻结会立即读取播放头。等服务端暂停生效后再刷新，不能沿用暂停前的插值。
  return wait_control(o, pa_stream_update_timing_info(o->stream, control_done, o),
                      deadline);
}

// 暂停确认并刷新时钟后，服务端已读取的前缀可能领先于插值播放位置。
// 仅修正撤销游标，不释放缓冲，不以读位置替代末帧的 drain 回执。
int sa_frozen_prefix(Output *o) {
  // 已暂停的流可能不会再收到控制回执。丢弃旧输出前必须确认游标仍属于原端点。
  const int64_t deadline = monotonic_us() + 250000;
  int status = check_route(o, deadline);
  for (;;) {
    if (status) return status;
    if (pa_stream_is_corked(o->stream) != 1) return 0;
    const pa_timing_info *t = pa_stream_get_timing_info(o->stream);
    if (!t || t->read_index_corrupt || t->write_index_corrupt ||
        t->write_index < 0 || (uint64_t)t->write_index != o->written ||
        t->read_index < 0 || (uint64_t)t->read_index <= o->returned ||
        (uint64_t)t->read_index > o->written) return 0;
    if ((uint64_t)t->read_index < o->written || o->drained == o->written) {
      uint64_t prefix = (uint64_t)t->read_index - o->returned;
      return prefix <= INT_MAX && prefix % pa_frame_size(&o->spec) == 0 ? (int)prefix : 0;
    }
    // 路由回复可能早于排空确认。只在读完且已有请求时共用原期限，
    // 避免将尚未确认的末帧算作已播放，或从旧游标重复提交整批音频。
    if (!o->drain) return 0;
    if (monotonic_us() >= deadline) return -3;
    nanosleep(&(struct timespec){0, 1000000}, NULL);
    status = wait_route(o, deadline);
  }
}
