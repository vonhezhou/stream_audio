#include <stdio.h>
#include <time.h>

int main(void) {
    struct timespec now;
    for (int i = 0; getchar() == '.'; ++i) {
        if (clock_gettime(CLOCK_MONOTONIC, &now)) return 1;
        if (printf("%d %lld\n", i, now.tv_sec * 1000000LL + now.tv_nsec / 1000) < 0 ||
            fflush(stdout)) return 2;
    }
    return ferror(stdin) != 0;
}
