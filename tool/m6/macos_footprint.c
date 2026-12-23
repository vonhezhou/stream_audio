// 读取子进程的内核计数，避免 vmmap 附加期间阻塞播放器。
#include <inttypes.h>
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    int pid = atoi(argv[1]);
    struct rusage_info_v0 usage = {0};
    if (pid <= 0 || proc_pid_rusage(pid, RUSAGE_INFO_V0, (rusage_info_t *)&usage)) {
        return 1;
    }
    printf("%" PRIu64 "\n", usage.ri_phys_footprint);
    return 0;
}
