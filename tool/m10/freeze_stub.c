// 仅用于独立探针，模拟已记录但 Dart 监听回调尚未消费的设备变化。
#include <stdint.h>
#include <stdlib.h>

static int pending;
static void (*listener)(int);
static int active;

// 仅映射 WAVEHDR 到 dwFlags。保留指针直到生产代码解除准备。
struct header {
  void *data;
  uint32_t length, recorded;
  uintptr_t user;
  uint32_t flags;
};
static struct header *queue[16];
static unsigned head, tail;
static int on_release, on_position;
void change_on_position(int code) { on_position = code; }

void return_blocks(unsigned count, int reason) {
  if (!count || head + count > tail) abort();
  for (unsigned i = 0; i < count; i++) queue[head + i]->flags |= 1;
  on_release = reason;
}

int sa_watch(void (*notify)(int), void **out) {
  if (listener) abort();
  pending = 0;
  listener = notify;
  *out = &pending;
  return 0;
}
void sa_unwatch(void *handle) {
  if (!listener || handle != &pending) abort();
  listener = NULL;
}
int sa_route_reason(void *handle) {
  if (!listener || handle != &pending) abort();
  return pending;
}
void change(int code) {
  pending = code;
  listener(code);
}
int waveOutOpen(void **handle, unsigned mapper, void *format, uintptr_t callback,
                uintptr_t instance, unsigned flags) {
  if (active) abort();
  active = 1;
  *handle = &active;
  return 0;
}
int waveOutPrepareHeader(void *h, void *p, unsigned n) { return 0; }
int waveOutUnprepareHeader(void *h, void *p, unsigned n) {
  if (head >= tail || queue[head++] != p) abort();
  if (head == tail && on_release) change(on_release);
  return 0;
}
int waveOutWrite(void *h, void *p, unsigned n) {
  if (tail == 16 || n < sizeof(struct header)) abort();
  queue[tail++] = p;
  return 0;
}
int waveOutGetPosition(void *h, unsigned *p, unsigned n) {
  if (n != 12 || p[0] != 4) abort();
  p[1] = 482;
  if (on_position) change(on_position);
  return 0;
}
int waveOutPause(void *h) { return 0; }
int waveOutRestart(void *h) { return 0; }
int waveOutReset(void *h) { return 0; }
int waveOutClose(void *h) {
  if (!active) abort();
  if (head != tail) abort();
  head = tail = on_release = on_position = 0;
  active = 0;
  return 0;
}
