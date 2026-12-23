// 仅供 pulse_suspend.py 的私有服务测试。真实事件循环送出请求后，暂缓处理回复。
#include <pulse/pulseaudio.h>

static pa_context *watched;
static int remaining, hold_reply;
static void (*on_sent)(void);

static void release_ack(void);
static int observe_iteration(pa_mainloop *loop, int block, int *result) {
  if (hold_reply) {
    if (hold_reply > 0) hold_reply--;
    return 0;
  }
  int sending = watched && on_sent && pa_context_is_pending(watched) > 0;
  int n = pa_mainloop_iterate(loop, block, result);
  release_ack();
  if (sending && n >= 0 && !pa_context_is_pending(watched) && --remaining == 0) {
    void (*callback)(void) = on_sent;
    on_sent = NULL;
    callback();
  }
  return n;
}

// 保留真实排空回调，只让本次读取看到落后一帧的服务端时钟。
static int stale;
static int64_t prefix;
static const pa_timing_info *observe_clock(pa_stream *stream) {
  const pa_timing_info *real = pa_stream_get_timing_info(stream);
  if (!stale || !real) return real;
  static pa_timing_info copy;
  copy = *real;
  if (stale == 3) copy.read_index_corrupt = 1;
  copy.read_index = (stale == 1 ? copy.write_index : prefix) - (int64_t)pa_frame_size(pa_stream_get_sample_spec(stream));
  return &copy;
}

#define pa_stream_get_timing_info observe_clock
#define pa_mainloop_iterate observe_iteration
#include "pulse.c"

int probe_resume(Output *o, int request, void (*callback)(void)) {
  remaining = request;
  watched = o->context;
  on_sent = callback;
  int status = sa_pause(o, 0);
  watched = NULL;
  on_sent = NULL;
  return status;
}

// 等真实 drain 已到达，但暂不把末帧归还给桌面队列。
int probe_drained(Output *o) {
  if (!o->written || o->drain) return -1;
  o->drain = pa_stream_drain(o->stream, drained, o);
  if (!o->drain) return -1;
  int64_t deadline = monotonic_us() + 3000000;
  while (o->drained != o->written || o->server_queries) {
    int status = sa_check(o);
    if (status) return status;
    if (monotonic_us() >= deadline) return -3;
    nanosleep(&(struct timespec){0, 1000000}, NULL);
  }
  return 0;
}

int probe_pending_collect(Output *o) {
  // 走生产订阅回调发起真实查询，只在本轮 collect 推迟处理回复。
  changed(o->context, PA_SUBSCRIPTION_EVENT_SERVER, 0, o);
  if (!o->server_queries) return -1;
  hold_reply = -1;
  int bytes = sa_collect(o);
  hold_reply = 0;
  return bytes;
}

// 桌面队列已回收全部音频，迟到 EOF 会在这次 collect 成功时直接完成。
int probe_empty_collect(Output *o, int timeout) {
  if (!o->written || o->written != o->returned) return -1;
  changed(o->context, PA_SUBSCRIPTION_EVENT_SERVER, 0, o);
  if (!o->server_queries) return -1;
  hold_reply = timeout ? -1 : 1;
  int status = sa_collect(o);
  hold_reply = 0;
  return status;
}

int probe_stale_clock(Output *o) {
  if (!o->written || o->drained != o->written || o->returned) return -1;
  stale = 1;
  int status = sa_collect(o);
  stale = 0;
  if (status || o->returned || !o->refresh) return -1;
  return 0;
}

// 真实排空后接收新数据，读位置仍只覆盖旧批次的部分帧。
int probe_append_collect(Output *o, int corrupt) {
  if (!o->drained || o->drained >= o->written || o->returned) return -1;
  prefix = (int64_t)o->drained;
  stale = corrupt ? 3 : 2;
  int bytes = sa_collect(o);
  stale = 0;
  return bytes;
}

// 仅供单连接冻结测试。真实排空回调到达后延迟交付，不改变路由查询进度。
static Output *held;
static void (*on_held)(void);
static int64_t due;
static int held_ms, received, delivered;

static void capture_ack(pa_stream *stream, int ok, void *data) {
  if (!ok) {
    drained(stream, ok, data);
    return;
  }
  held = data;
  received = 1;
  due = monotonic_us() + held_ms * 1000;
}

static void release_ack(void) {
  if (held && !held->server_queries && on_held) {
    void (*callback)(void) = on_held;
    on_held = NULL;
    callback();
  }
  if (held && monotonic_us() >= due) {
    drained(held->stream, 1, held);
    held = NULL;
    delivered = 1;
  }
}

int probe_delay_ack(Output *o, int ms) {
  if (o->drain || held || ms <= 0) return -1;
  held_ms = ms;
  received = delivered = 0;
  o->drain = pa_stream_drain(o->stream, capture_ack, o);
  return o->drain ? 0 : -1;
}

void probe_on_held(void (*callback)(void)) {
  on_held = callback;
}

int probe_drop_ack(void) {
  on_held = NULL;
  held = NULL;
  return received + delivered;
}
