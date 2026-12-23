// 仅供独立的 API 33 测试模拟器。输入由 virtio_fill.py 生成，去掉 WAV 头。
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sound/asound.h>

enum { PERIOD = 1056, CAPACITY = PERIOD * 4, FRAMES = 84480 };
static short pcm[FRAMES][2];
static int fd;
static atomic_int done;
static struct sample {
    long long start, end;
    unsigned long appl, hw;
    int state;
} samples[10000];
static int count;

static void check(int rc, const char *what) {
    if (rc < 0) { perror(what); exit(1); }
}

static long long now(void) {
    struct timespec t;
    check(clock_gettime(CLOCK_MONOTONIC, &t), "clock");
    return t.tv_sec * 1000000LL + t.tv_nsec / 1000;
}

static void *observe(void *unused) {
    (void)unused;
    do {
        struct snd_pcm_status s = {0};
        long long start = now();
        check(ioctl(fd, SNDRV_PCM_IOCTL_STATUS, &s), "status");
        samples[count++] = (struct sample){start, now(), s.appl_ptr, s.hw_ptr, s.state};
        if (count == 10000) exit(2);
        usleep(1000);
    } while (!atomic_load(&done));
    return NULL;
}

static void exact(struct snd_pcm_hw_params *hw, int param, unsigned value) {
    struct snd_interval *range = &hw->intervals[param - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL];
    range->integer = 1;
    range->min = range->max = value;
}

static void configure(void) {
    struct snd_pcm_hw_params hw = {.rmask = UINT_MAX};
    hw.masks[SNDRV_PCM_HW_PARAM_ACCESS].bits[0] = 1u << SNDRV_PCM_ACCESS_RW_INTERLEAVED;
    hw.masks[SNDRV_PCM_HW_PARAM_FORMAT].bits[0] = 1u << SNDRV_PCM_FORMAT_S16_LE;
    hw.masks[SNDRV_PCM_HW_PARAM_SUBFORMAT].bits[0] = 1u << SNDRV_PCM_SUBFORMAT_STD;
    for (int i = SNDRV_PCM_HW_PARAM_FIRST_INTERVAL; i <= SNDRV_PCM_HW_PARAM_LAST_INTERVAL; ++i)
        hw.intervals[i - SNDRV_PCM_HW_PARAM_FIRST_INTERVAL].max = UINT_MAX;
    exact(&hw, SNDRV_PCM_HW_PARAM_RATE, 48000);
    exact(&hw, SNDRV_PCM_HW_PARAM_CHANNELS, 2);
    exact(&hw, SNDRV_PCM_HW_PARAM_PERIOD_SIZE, PERIOD);
    exact(&hw, SNDRV_PCM_HW_PARAM_PERIODS, 4);
    check(ioctl(fd, SNDRV_PCM_IOCTL_HW_PARAMS, &hw), "hw");
    struct snd_pcm_sw_params sw = {
        .period_step = 1, .avail_min = PERIOD, .xfer_align = 1,
        .start_threshold = CAPACITY, .stop_threshold = CAPACITY
    };
    check(ioctl(fd, SNDRV_PCM_IOCTL_SW_PARAMS, &sw), "sw");
    check(ioctl(fd, SNDRV_PCM_IOCTL_PREPARE), "prepare");
}

int main(int argc, char **argv) {
    int starve = argc == 2 && !strcmp(argv[1], "--starve");
    if (argc != 1 && !starve) return 2;
    if (fread(pcm, sizeof pcm, 1, stdin) != 1 || getchar() != EOF) return 2;
    fd = open("/dev/snd/pcmC0D0p", O_WRONLY);
    check(fd, "open");
    configure();
    pthread_t thread;
    if (pthread_create(&thread, NULL, observe, NULL)) return 3;
    long long begin[FRAMES/CAPACITY], end[FRAMES/CAPACITY];
    int written = 0;
    for (int i = 0; i < FRAMES/CAPACITY; ++i) {
        // 正对照主动断供超过整环时长。不要自动重启设备或吞掉 EPIPE。
        if (starve && i == 8) usleep(160000);
        struct snd_xferi x = {.buf = pcm[i*CAPACITY], .frames = CAPACITY};
        begin[i] = now();
        int rc = ioctl(fd, SNDRV_PCM_IOCTL_WRITEI_FRAMES, &x);
        if (starve && rc < 0 && errno == EPIPE) break;
        check(rc, "write");
        end[i] = now();
        ++written;
        if (x.result != CAPACITY) { fprintf(stderr, "short write %ld\n", x.result); return 4; }
    }
    atomic_store(&done, 1);
    if (pthread_join(thread, NULL)) return 5;
    close(fd);
    // 所有日志延迟到写入结束，避免 adb 管道影响采样线程。
    for (int i = 0; i < written; ++i)
        printf("W %lld %lld %d\n", begin[i], end[i], (i+1)*CAPACITY);
    for (int i = 0; i < count; ++i) {
        struct sample s = samples[i];
        printf("S %lld %lld %lu %lu %d\n", s.start, s.end, s.appl, s.hw, s.state);
    }
    if (starve && (written != 8 || samples[count-1].state != SNDRV_PCM_STATE_XRUN)) return 6;
    return 0;
}
