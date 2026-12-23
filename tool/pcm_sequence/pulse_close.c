// 仅用于 linux_wave.py 创建的私有服务。包含实现以主动触发在途刷新。
#ifdef NDEBUG
#error "This probe requires assertions"
#endif
#include "pulse.c"
#include <assert.h>
#include <stdio.h>

int main(void) {
  const char *runtime = getenv("PULSE_RUNTIME_PATH");
  const char *server = getenv("PULSE_SERVER");
  const char *sink = getenv("PULSE_SINK");
  char expected[1024];
  if (!runtime || !server || !sink || strcmp(sink, "sequence") ||
      snprintf(expected, sizeof(expected), "unix:%s/native", runtime) >= (int)sizeof(expected) ||
      strcmp(expected, server)) return 2;
  const uint8_t data[24000] = {0};
  int pending = 0, paused = 0;
  for (int i = 0; i < 240; ++i) {
    Output *o = sa_connect();
    assert(o && sa_play(o, 48000, 1) == 0);
    assert(sa_write(o, data, sizeof(data)) == 0);
    int64_t end = monotonic_us() + 80000;
    do {
      int n = sa_collect(o);
      assert(n >= 0 && n % 2 == 0 && o->returned <= o->written);
      if (!(i % 2)) confirmed_limit(o, o->written - 2);
      if (o->refresh && pa_operation_get_state(o->refresh) == PA_OPERATION_RUNNING) break;
      nanosleep(&(struct timespec){0, 2000000}, NULL);
    } while (monotonic_us() < end);
    if (i % 2) {
      assert(sa_pause(o, 1) == 0);
      assert(sa_collect(o) >= 0);
      int prefix = sa_frozen_prefix(o);
      assert(prefix >= 0 && prefix % 2 == 0 && prefix + o->returned <= o->written);
      ++paused;
    } else if (o->refresh && pa_operation_get_state(o->refresh) == PA_OPERATION_RUNNING) {
      ++pending;
    }
    sa_disconnect(o);
  }
  printf("cycles=240 paused=%d inFlightRefresh=%d\n", paused, pending);
  return pending != 120 || paused != 120;
}
