// 单输出探针。按调用顺序写固定数组，断开后再落盘，不在播放时做文件 I/O。
#include <stdio.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <pulse/pulseaudio.h>

// 可选的同连接异步时钟请求。只在探针中启用，响应时刻是接收上界。
#ifndef SA_TRACE_LIMIT
#define SA_TRACE_LIMIT 16384
#endif
static int active;
typedef struct {
  int64_t end, sample, read, since;
  int playing;
} Reply;
static Reply replies[SA_TRACE_LIMIT];
static size_t count;

static int64_t monotonic_us(void);
#ifdef SA_FLUSH_TRACE
#ifndef SA_SOURCE_TRACE
#error "SA_FLUSH_TRACE requires SA_SOURCE_TRACE"
#endif
#include <pthread.h>
// 只保留最近一次回收和单次尾部转换，不将其他线程的 CPU 时间相减。
static struct {
  int64_t wall[4], cpu[4];
  pthread_t thread;
  int frames;
} flush;
static void stamp(int i) {
  if (!i) flush.thread = pthread_self();
  else if (!flush.thread || !pthread_equal(flush.thread, pthread_self())) abort();
  struct timespec cpu;
  flush.wall[i] = monotonic_us();
  if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpu)) abort();
  flush.cpu[i] = (int64_t)cpu.tv_sec * 1000000 + cpu.tv_nsec / 1000;
}
#endif

#ifdef SA_SOURCE_TRACE
// 仅跟踪一个未撤销的共享输出，终态补足滤波上下文不属于真实输入。
#define sa_resample_step inner_resample_step
#include "resample.c"
#undef sa_resample_step
static int64_t submitted;
static int64_t source_frames[SA_TRACE_LIMIT];
int sa_resample_step(SwrContext *s, const uint8_t *src, int frames,
                     uint8_t *dst, int limit) {
#ifdef SA_FLUSH_TRACE
  if (!frames) {
    if (flush.wall[1]) abort();
    stamp(1);
  }
#endif
  int result = inner_resample_step(s, src, frames, dst, limit);
#ifdef SA_FLUSH_TRACE
  if (!frames) {
    stamp(2);
    flush.frames = result;
  }
#endif
  if (result >= 0) submitted += frames;
  return result;
}
#endif

// 仅用于单流定点对照。按目标帧触发，避免依赖 Flutter 启动耗时。
static struct { int64_t frame, start, end; } stops[3];
static int stage;
static void hold(int index, int64_t frame) {
  stops[index].frame = frame;
  stops[index].start = monotonic_us();
  nanosleep(&(struct timespec){0, 25000000}, NULL);
  stops[index].end = monotonic_us();
}

static void acknowledged(pa_stream *stream, int ok, void *data) {
  if (!ok) return;
  Reply *r = data;
  struct timespec now;
  struct timeval wall;
  clock_gettime(CLOCK_MONOTONIC, &now);
  gettimeofday(&wall, NULL);
  r->end = (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
  const pa_timing_info *t = pa_stream_get_timing_info(stream);
  if (!t || !t->synchronized_clocks || t->read_index_corrupt || t->read_index < 0) return;
  r->sample = r->end - ((int64_t)(wall.tv_sec - t->timestamp.tv_sec) * 1000000 +
                       wall.tv_usec - t->timestamp.tv_usec);
  const int64_t frame_bytes = pa_frame_size(pa_stream_get_sample_spec(stream));
  r->read = t->read_index / frame_bytes;
  r->since = t->since_underrun < 0 ? -1 : t->since_underrun / frame_bytes;
  r->playing = t->playing;
}

#ifdef SA_RELEASE_TRACE
// 私有服务禁用共享内存。每块单独持有至 libpulse 通知写出，不复用 Dart 暂存区。
typedef struct {
  uint8_t bytes[4096];
  int64_t *released;
} Packet;
static Packet packets[128];
static int64_t releases[SA_TRACE_LIMIT];

static void written_out(void *bytes) {
  Packet *packet = bytes;
  *packet->released = monotonic_us();
  packet->released = NULL;
}
#endif

static int traced_write(pa_stream *stream, const void *data, size_t size,
                        pa_free_cb_t release, int64_t offset, pa_seek_mode_t mode) {
#ifdef SA_RELEASE_TRACE
  if (count >= sizeof(releases)/sizeof(*releases) || release || size > sizeof(packets[0].bytes))
    abort();
  Packet *packet = packets;
  while (packet < packets + 128 && packet->released) ++packet;
  if (packet == packets + 128) abort();
  packet->released = &releases[count];
  memcpy(packet->bytes, data, size);
  int result = pa_stream_write(stream, packet->bytes, size, written_out, offset, mode);
  if (result < 0) packet->released = NULL;
#else
  int result = pa_stream_write(stream, data, size, release, offset, mode);
#endif
  if (result == 0 && stage == 2) hold(1, stops[1].frame);
  if (result == 0 && active) {
    if (count >= sizeof(replies) / sizeof(replies[0])) abort();
    pa_operation *op = pa_stream_update_timing_info(stream, acknowledged, &replies[count]);
    if (!op) abort();
    pa_operation_unref(op);
  }
  return result;
}

#ifdef SA_REFRESH_TRACE
// 仅给 sa_collect 现有的读位置查询附加回调。控制命令和主动写入探针不变。
static pa_operation *traced_refresh(pa_stream *stream, pa_stream_success_cb_t cb, void *data) {
  if (cb || data) return pa_stream_update_timing_info(stream, cb, data);
  if (count >= sizeof(replies) / sizeof(replies[0])) abort();
  return pa_stream_update_timing_info(stream, acknowledged, &replies[count]);
}
#define pa_stream_update_timing_info traced_refresh
#endif
#define pa_stream_write traced_write
#define sa_write inner_write
#define sa_collect inner_collect
#define sa_pause inner_pause
#define sa_disconnect inner_disconnect
#include "pulse.c"
#undef pa_stream_update_timing_info
#undef pa_stream_write
#undef sa_write
#undef sa_collect
#undef sa_pause
#undef sa_disconnect

typedef struct {
  char kind;
  int64_t start, end, written, returned, read, underflow;
  int pending, playing, synced;
  int64_t since, age, wall;
} Event;

static Event events[SA_TRACE_LIMIT];

static int record(Output *o, char kind, int64_t start, int status) {
  if (count >= sizeof(events) / sizeof(events[0])) abort();
  const pa_timing_info *t = pa_stream_get_timing_info(o->stream);
  int64_t read = t && !t->read_index_corrupt ? t->read_index : -1;
  int64_t underflow = pa_stream_get_underflow_index(o->stream);
  struct timeval now;
  gettimeofday(&now, NULL);
  int64_t age = t ? (int64_t)(now.tv_sec-t->timestamp.tv_sec)*1000000 +
      now.tv_usec-t->timestamp.tv_usec : -1;
#ifdef SA_SOURCE_TRACE
  source_frames[count] = submitted;
#endif
  const int64_t frame_bytes = pa_frame_size(&o->spec);
  events[count++] = (Event){kind, start, monotonic_us(), o->written / frame_bytes,
      o->returned / frame_bytes, read < 0 ? -1 : read / frame_bytes,
      underflow < 0 ? -1 : underflow / frame_bytes, pa_context_is_pending(o->context),
      t ? t->playing : -1, t ? t->synchronized_clocks : 0,
      t && t->since_underrun >= 0 ? t->since_underrun / frame_bytes : -1, age, (int64_t)now.tv_sec * 1000000 + now.tv_usec};
  return status;
}

int sa_write(Output *o, const uint8_t *bytes, int size) {
#ifdef SA_FLUSH_TRACE
  if (flush.wall[2] && !flush.wall[3]) stamp(3);
#endif
  const int64_t frame_bytes = pa_frame_size(&o->spec);
  int64_t frame = o->written / frame_bytes;
  stage = 0;
  if (getenv("SA_STAGE_PROBE")) {
    if (frame >= 22050 && !stops[0].start) hold(0, frame);
    if (frame >= 44100 && !stops[1].start) {
      stops[1].frame = frame;
      stage = 2;
    }
  }
  int64_t start = monotonic_us();
  const char *mode = getenv("SA_SERVICE_TRACE");
  active = mode && !strcmp(mode, "active");
  int status = record(o, 'W', start, inner_write(o, bytes, size));
  if (!status && frame >= 66150 && !stops[2].start && getenv("SA_STAGE_PROBE"))
    hold(2, o->written / frame_bytes);
  return status;
}

int sa_collect(Output *o) {
  int64_t start = monotonic_us();
  int status = record(o, 'C', start, inner_collect(o));
#ifdef SA_FLUSH_TRACE
  if (!flush.wall[1]) stamp(0);
#endif
  return status;
}

int sa_pause(Output *o, int paused) {
  int64_t start = monotonic_us();
  return record(o, paused ? 'P' : 'R', start, inner_pause(o, paused));
}

void sa_disconnect(Output *o) {
#ifdef SA_RELEASE_TRACE
  // 断开时丢弃缓冲也会触发释放，不能计入写出。
  int64_t closing = monotonic_us();
#endif
  inner_disconnect(o);
  const char *path = getenv("SA_TIMELINE");
  if (!path || !count) return;
  int slot = getenv("SA_SLOT_TRACE") != NULL;
  FILE *file = fopen(path, slot ? "a" : "w");
  if (!file) abort();
  if (slot) fputs("G\n", file);
  int codec = slot || getenv("SA_CODEC_TRACE") != NULL;
  for (size_t i = 0; i < count; ++i) {
    Event e = events[i];
    Reply r = replies[i];
    fprintf(file, "%c %lld %lld %lld %lld %lld %lld %d %d %d %lld %lld %lld %lld %lld %lld %d", e.kind,
        (long long)(e.start-events[0].start), (long long)(e.end-events[0].start),
        (long long)e.written, (long long)e.returned, (long long)e.read, (long long)e.underflow, e.pending,
        e.playing, e.synced, (long long)e.since, (long long)e.age,
        r.end ? (long long)(r.end-events[0].start) : -1LL,
        r.sample ? (long long)(r.sample-events[0].start) : -1LL,
        (long long)r.read, (long long)r.since, r.playing);
    if (codec) fprintf(file, " %lld", (long long)e.wall);
#ifdef SA_SOURCE_TRACE
    if (codec) fprintf(file, " %lld", (long long)source_frames[i]);
#endif
#ifdef SA_RELEASE_TRACE
    fprintf(file, " %lld", releases[i] && releases[i] < closing
        ? (long long)(releases[i]-events[0].start) : -1LL);
    releases[i] = 0;
#endif
    fputc(10, file);
  }
  for (int i = 0; i < 3; ++i) {
    if (stops[i].start)
      fprintf(file, "I %d %lld %lld %lld\n", i, (long long)stops[i].frame,
              (long long)(stops[i].start-events[0].start),
              (long long)(stops[i].end-events[0].start));
  }
#ifdef SA_FLUSH_TRACE
  if (flush.wall[3]) {
    fprintf(file, "F %d", flush.frames);
    for (int i = 0; i < 4; ++i)
      fprintf(file, " %lld %lld", (long long)(flush.wall[i]-events[0].start),
              (long long)(flush.cpu[i]-flush.cpu[0]));
    fputc(10, file);
  }
  memset(&flush, 0, sizeof(flush));
#endif
  memset(stops, 0, sizeof(stops));
  if (fclose(file)) abort();
  memset(replies, 0, count*sizeof(*replies));
  count = 0;
#ifdef SA_SOURCE_TRACE
  submitted = 0;
#endif
}
