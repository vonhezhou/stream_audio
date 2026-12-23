// 仅采样本轮测试子进程。进程退出或 PID 被复用时结束。
#include <inttypes.h>
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <unistd.h>

static int64_t epoch_us(void) {
    struct timeval t;
    if (gettimeofday(&t, NULL)) exit(1);
    return (int64_t)t.tv_sec * 1000000 + t.tv_usec;
}

int main(int argc, char **argv) {
    if (argc == 1) return epoch_us() > 0 ? 0 : 1;
    if (argc != 2) return 2;
    int pid = atoi(argv[1]);
    if (pid <= 0) return 2;
    uint64_t start = 0;
    for (;;) {
        struct rusage_info_v0 usage = {0};
        int64_t begin = epoch_us();
        if (proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&usage)) {
            return start ? 0 : 1;
        }
        int64_t end = epoch_us();
        if (!start) start = usage.ri_proc_start_abstime;
        if (start != usage.ri_proc_start_abstime) return 0;
        printf("%d %" PRId64 " %" PRId64 " %" PRIu64 " %" PRIu64 "\n",
               pid, begin, end, usage.ri_user_time, usage.ri_system_time);
        usleep(1000);
    }
}
