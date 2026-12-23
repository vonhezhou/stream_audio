// 在独占的 PulseAudio 空输出上隔离原生播放，比较两种轮询频率。
#include "pulse.c"
#include <stdio.h>
#include <unistd.h>
#include <sys/resource.h>
#include <libproc.h>
#include <inttypes.h>

int main(int argc, char **argv) {
  const char *runtime = getenv("PULSE_RUNTIME_PATH");
  const char *server = getenv("PULSE_SERVER");
  const char *sink = getenv("PULSE_SINK");
  char expected[1024];
  if (argc != 2 || !runtime || !server || !sink || strcmp(sink, "sequence") ||
      snprintf(expected, sizeof(expected), "unix:%s/native", runtime) >= (int)sizeof(expected) ||
      strcmp(expected, server)) return 2;
  int ms = atoi(argv[1]);
  if (ms != 5 && ms != 20) return 2;
  Output *o = sa_connect();
  if (!o || sa_play(o, 48000, 1)) return 1;
  const uint8_t block[1920] = {0};
  const uint64_t total = 96000ULL * 480;
  int64_t start = monotonic_us(), progress = start;
  unsigned polls = 0, writes = 0, inflight = 0, sample = 1;
  while (o->returned < total) {
    int n = sa_collect(o);
    ++polls;
    if (n < 0 || n % 2 || o->returned > o->written) return 1;
    if (o->refresh && pa_operation_get_state(o->refresh) == PA_OPERATION_RUNNING) ++inflight;
    if (n) progress = monotonic_us();
    if (monotonic_us() - progress > 10000000) return 1;
    while (o->written < total && o->written - o->returned + sizeof(block) <= 48000) {
      if (sa_write(o, block, sizeof(block))) return 1;
      ++writes;
    }
    if (o->returned >= sample * 960000ULL) {
      struct rusage_info_v0 usage = {0};
      if (proc_pid_rusage(getpid(), RUSAGE_INFO_V0, (rusage_info_t *)&usage)) return 1;
      printf("%d,%u,%" PRId64 ",%u,%u,%u,%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 "\n",
             ms, sample*10, (monotonic_us()-start)/1000, polls, writes, inflight,
             o->returned, usage.ri_resident_size, usage.ri_phys_footprint,
             (usage.ri_user_time + usage.ri_system_time));
      fflush(stdout);
      ++sample;
    }
    if (o->returned != total) nanosleep(&(struct timespec){0, ms*1000000}, NULL);
  }
  sa_disconnect(o);
  return writes != 24000 || sample != 49;
}
