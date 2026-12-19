#include <pulse/pulseaudio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// 一个播放 isolate 独占一个事件循环。暂停及尚未收到压缩帧时仍订阅默认输出。
typedef struct {
  pa_mainloop *loop;
  pa_context *context;
  pa_stream *stream;
  pa_operation *drain;
  char *device;
  int error;
  uint64_t written, returned, drained;
  pa_sample_spec spec;
} Output;

static void server(pa_context *ctx, const pa_server_info *info, void *data) {
  (void)ctx;
  Output *o = data;
  if (!info || !info->default_sink_name) o->error = -2;
  else if (!o->device) o->device = strdup(info->default_sink_name);
  else if (strcmp(info->default_sink_name, o->device)) o->error = -2;
}

static void changed(pa_context *ctx, pa_subscription_event_type_t type,
                    uint32_t index, void *data) {
  (void)type;
  (void)index;
  pa_operation *op = pa_context_get_server_info(ctx, server, data);
  if (op) pa_operation_unref(op);
  else ((Output *)data)->error = -1;
}

static void subscribed(pa_context *ctx, int ok, void *data) {
  if (ok) changed(ctx, 0, 0, data);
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

static int wait_ready(Output *o) {
  // 仅建连时等待，限制服务无响应对 stop/dispose 的影响。
  for (int i = 0; i < 2000; i++) {
    int status = sa_check(o);
    if (status) return status;
    if (o->stream ? pa_stream_get_state(o->stream) == PA_STREAM_READY :
                   o->device != NULL) return 0;
    nanosleep(&(struct timespec){0, 1000000}, NULL);
  }
  return -1;
}

static void state(pa_context *ctx, void *data) {
  if (pa_context_get_state(ctx) != PA_CONTEXT_READY) return;
  pa_context_set_subscribe_callback(ctx, changed, data);
  pa_operation *op = pa_context_subscribe(ctx, PA_SUBSCRIPTION_MASK_SERVER,
                                          subscribed, data);
  if (op) pa_operation_unref(op);
  else ((Output *)data)->error = -1;
}

Output *sa_connect(void) {
  Output *o = calloc(1, sizeof(*o));
  if (!o) return NULL;
  o->loop = pa_mainloop_new();
  if (!o->loop) goto fail;
  o->context = pa_context_new(pa_mainloop_get_api(o->loop), "stream_audio");
  if (!o->context) goto fail;
  pa_context_set_state_callback(o->context, state, o);
  if (pa_context_connect(o->context, NULL, PA_CONTEXT_NOAUTOSPAWN, NULL) < 0 ||
      wait_ready(o)) goto fail;
  return o;
fail:
  sa_disconnect(o);
  return NULL;
}

static void moved(pa_stream *stream, void *data) {
  (void)stream;
  ((Output *)data)->error = -2;
}

int sa_play(Output *o, int rate, int channels) {
  o->spec = (pa_sample_spec){PA_SAMPLE_S16LE, rate, channels};
  o->stream = pa_stream_new(o->context, "Playback", &o->spec, NULL);
  if (!o->stream) return -1;
  pa_stream_set_moved_callback(o->stream, moved, o);
  // prebuf 为零时服务端会持续补静音，短流无法可靠收到 drain。
  pa_buffer_attr attr = {UINT32_MAX, pa_usec_to_bytes(40000, &o->spec),
                         1, UINT32_MAX, UINT32_MAX};
  if (pa_stream_connect_playback(o->stream, o->device, &attr,
      PA_STREAM_INTERPOLATE_TIMING | PA_STREAM_AUTO_TIMING_UPDATE |
      PA_STREAM_ADJUST_LATENCY, NULL, NULL) < 0) return -1;
  return wait_ready(o);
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
  return 0;
}

int sa_collect(Output *o) {
  int status = sa_check(o);
  if (status) return status;
  if (o->returned == o->written) return 0;
  if (!o->drain) {
    o->drain = pa_stream_drain(o->stream, drained, o);
    if (!o->drain) return -1;
  }
  // 插值时钟只回收中间帧，最后一帧必须等服务端 drain 确认。
  uint64_t played = o->drained;
  pa_usec_t time;
  if (played < o->written && pa_stream_get_time(o->stream, &time) == 0) {
    uint64_t estimate = pa_usec_to_bytes(time, &o->spec);
    uint64_t limit = o->written - pa_frame_size(&o->spec);
    if (estimate > limit) estimate = limit;
    if (estimate > played) played = estimate;
  }
  if (played <= o->returned) return 0;
  int bytes = played - o->returned;
  o->returned = played;
  return bytes;
}

static void corked(pa_stream *stream, int ok, void *data) {
  (void)stream;
  if (!ok) ((Output *)data)->error = -1;
}

int sa_pause(Output *o, int paused) {
  pa_operation *op = pa_stream_cork(o->stream, paused, corked, o);
  if (!op) return -1;
  pa_operation_unref(op);
  return sa_check(o);
}
