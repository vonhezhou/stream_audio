"""Generate a temporary, single-playback PulseAudio 17.0 null-sink timing module."""
import hashlib
from pathlib import Path
import sys


def generate(source):
    if hashlib.sha256(source).hexdigest() != '534873cd74a3697ed18507b4fa3f002af690d35561a5560698bdbd12d1871b25':
        raise ValueError('Expected unmodified PulseAudio 17.0 src/pulsecore/protocol-native.c')
    lines = source.decode().splitlines(keepends=True)
    # 单个私有空输出，主线程和输出线程分别记录，在输出解除连接后再写文件。
    lines[149] += r'''
#include <sys/time.h>
#include <time.h>
#include <stdio.h>
extern void sa_watch_playback(pa_pstream *p);
extern void sa_sample_pending(void);
typedef struct {
    int n;
    struct { char kind; long long us, bytes, cpu; } rows[65536];
} sa_records;
static sa_records sa_received, sa_output;
#ifdef SA_THREAD_SAMPLE
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
static pthread_t sa_sampler;
static thread_t sa_main;
static atomic_bool sa_done;
static sa_records sa_states;
#ifdef SA_SAMPLE_SOCKET
extern long long sa_socket_lower_bound(void);
static sa_records sa_frontiers;
#endif
static long long sa_time_us(void) {
    struct timeval t;
    gettimeofday(&t, NULL);
    return (long long)t.tv_sec * 1000000 + t.tv_usec;
}
static void *sa_sample_main(void *unused) {
    while (!atomic_load(&sa_done)) {
        thread_basic_info_data_t info;
        mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
        if (sa_states.n >= 65536) abort();
        int i = sa_states.n++;
        sa_states.rows[i].kind = 'S';
        sa_states.rows[i].us = sa_time_us();
        if (thread_info(sa_main, THREAD_BASIC_INFO, (thread_info_t)&info, &count)
                != KERN_SUCCESS) abort();
        sa_states.rows[i].cpu = sa_time_us();
        sa_states.rows[i].bytes = info.run_state;
#ifdef SA_SAMPLE_SOCKET
        sa_frontiers.rows[i].kind = 'Z';
        sa_frontiers.rows[i].us = sa_time_us();
        sa_frontiers.rows[i].bytes = sa_socket_lower_bound();
        sa_frontiers.rows[i].cpu = sa_time_us();
        sa_frontiers.n++;
#endif
        nanosleep(&(struct timespec){0, 1000000}, NULL);
    }
    return NULL;
}
#endif
#ifdef SA_DELAY_DRAIN
static long long sa_playback_bytes;
static int sa_delayed;
#endif
static void sa_note(sa_records *r, char kind, long long bytes) {
    struct timeval t;
    if (r->n >= 65536) abort();
    if (r == &sa_received) {
        struct timespec cpu;
        if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpu)) abort();
        r->rows[r->n].cpu = (long long)cpu.tv_sec * 1000000 + cpu.tv_nsec / 1000;
    }
    gettimeofday(&t, NULL);
    r->rows[r->n].kind = kind;
    r->rows[r->n].bytes = bytes;
    r->rows[r->n++].us = (long long)t.tv_sec * 1000000 + t.tv_usec;
}
void sa_socket_event(char kind, long long value) {
    sa_note(&sa_received, kind, value);
}
static void sa_save(FILE *file, sa_records *r) {
    for (int i=0; i<r->n; i++)
        fprintf(file, "%c %lld %lld %lld\n", r->rows[i].kind, r->rows[i].us, r->rows[i].bytes, r->rows[i].cpu);
}
'''
    lines[1044] += "    sa_watch_playback(c->pstream);\n"
    lines[1044] += r'''
#ifdef SA_THREAD_SAMPLE
    sa_main = pthread_mach_thread_np(pthread_self());
    if (pthread_create(&sa_sampler, NULL, sa_sample_main, NULL)) abort();
#endif
'''
    lines[636] += r'''
#ifdef SA_THREAD_SAMPLE
    atomic_store(&sa_done, 1);
    if (pthread_join(sa_sampler, NULL) || !sa_states.n) abort();
#endif
'''
    lines[636] += "    sa_watch_playback(NULL);\n"
    lines[369] += "            sa_sample_pending();\n"
    lines[2897] += "    sa_sample_pending();\n"
    lines[369] += "            sa_note(&sa_received, 'M', chunk->length);\n"
    lines[2897] += "    sa_note(&sa_received, 'L', 0);\n"
    lines[2898] += "    sa_note(&sa_received, 'T', 0);\n"
    lines[5085] += "        sa_note(&sa_received, 'R', chunk->length);\n"
    lines[5085] += r'''
#ifdef SA_DELAY_DRAIN
        sa_playback_bytes += chunk->length;
#endif
'''
    lines[2845] += r'''
    sa_note(&sa_received, 'K', 0);
#ifdef SA_DELAY_DRAIN
    if (!sa_delayed && sa_playback_bytes >= 88200) {
        sa_delayed = 1;
        sa_note(&sa_received, 'Y', 0);
        nanosleep(&(struct timespec){0, 25000000}, NULL);
    }
#endif
'''
    lines[1347] += "            if (chunk) sa_note(&sa_output, 'Q', pa_memblockq_get_write_index(s->memblockq));\n"
    # 记录主线程回复路由和排空的顺序，时钟查询也可能阻塞主线程。
    lines[743] += "\n#ifdef SA_DELAY_EMPTY_DRAIN_MS\n            sa_note(&sa_received, 'G', 0);\n#endif\n"
    lines[3719] += "\n#ifdef SA_DELAY_EMPTY_DRAIN_MS\n    sa_note(&sa_received, 'O', 0);\n#endif\n"
    lines[1406] += r'''
#ifdef SA_DELAY_EMPTY_DRAIN_MS
                if (!pa_memblockq_is_readable(s->memblockq)) {
                    sa_note(&sa_output, 'J', pa_memblockq_get_read_index(s->memblockq));
                    nanosleep(&(struct timespec){0, SA_DELAY_EMPTY_DRAIN_MS * 1000000L}, NULL);
                    sa_note(&sa_output, 'N', pa_memblockq_get_read_index(s->memblockq));
                }
#endif
'''
    lines[1531] += "    sa_note(&sa_output, 'D', pa_memblockq_get_read_index(s->memblockq));\n"
    lines[1475] += "    if (!s->is_underrun) sa_note(&sa_output, 'U', pa_memblockq_get_read_index(s->memblockq));\n"
    lines[642] += r'''
    // 顺序重开的第二个输出不参与首段回执归因。
    static int first_saved;
    if (getenv("SA_PRIVATE_TIMES") && !first_saved) {
        first_saved = getenv("SA_FIRST_OUTPUT_ONLY") != NULL;
        FILE *file = fopen(getenv("SA_PRIVATE_TIMES"), "wx");
        if (!file) abort();
        sa_save(file, &sa_received);
        sa_save(file, &sa_output);
#ifdef SA_THREAD_SAMPLE
        sa_save(file, &sa_states);
#ifdef SA_SAMPLE_SOCKET
        sa_save(file, &sa_frontiers);
#endif
#endif
        if (fclose(file)) abort();
    }
'''
    return ''.join(lines)


def socket_probe(source):
    if hashlib.sha256(source).hexdigest() != '318e43f21968626cb7c9340da83a58f9fa27e282da41b26123f1e254ec9a5e7e':
        raise ValueError('Expected unmodified PulseAudio 17.0 src/pulsecore/pstream.c')
    lines = source.decode().splitlines(keepends=True)
    lines[191] += r'''
#include <sys/ioctl.h>
#include <time.h>
extern void sa_socket_event(char kind, long long value);
static pa_pstream *sa_playback;
#ifdef SA_SAMPLE_SOCKET
#include <stdatomic.h>
static atomic_llong sa_cursor;
static int sa_sample_fd;
long long sa_socket_lower_bound(void) {
    int available = 0;
    // 先取已读偏移。并发读取只会低估到达量，不能反过来把同一批字节计算两次。
    long long cursor = atomic_load(&sa_cursor);
    if (ioctl(sa_sample_fd, FIONREAD, &available) < 0 || available < 0) abort();
    return cursor + available;
}
#else
static long long sa_cursor;
#endif
void sa_watch_playback(pa_pstream *p) {
    sa_playback = p;
#ifdef SA_SAMPLE_SOCKET
    // 在启动采样前固定描述符，停止并等待采样退出后才解除注册。
    sa_sample_fd = p ? pa_iochannel_get_recv_fd(p->io) : -1;
#endif
    sa_cursor = 0;
}
void sa_sample_pending(void) {
    int available = 0;
    if (!sa_playback) return;
    sa_socket_event('I', sa_cursor);
    if (ioctl(pa_iochannel_get_recv_fd(sa_playback->io), FIONREAD, &available) < 0)
        abort();
    sa_socket_event('V', sa_cursor + available);
}
'''
    # 同一连接的控制包也占偏移。只记录字节位置，不保留控制包内容。
    lines[925] += "    if (p == sa_playback) sa_cursor += r;\n"
    # 共享内存模式下，套接字中只有引用。P 是引用末端，W 是引用指向的音频长度。
    lines[1003] += r'''
#ifdef SA_SHM_TRACE
                if (p == sa_playback) {
                    if (re == &p->readsrb) abort();
                    sa_socket_event('P', sa_cursor + length);
                    sa_socket_event('J', length);
                }
#endif
'''
    lines[1045] += r'''
#ifdef SA_SHM_TRACE
            if (p == sa_playback)
                sa_socket_event('W', ntohl(re->shm_info[PA_PSTREAM_SHM_LENGTH]));
#endif
'''
    lines[1007] += r'''
                int available = 0;
                sa_socket_event('P', sa_cursor + length);
                sa_socket_event('H', length);
                if (ioctl(pa_iochannel_get_recv_fd(p->io), FIONREAD, &available) < 0)
                    abort();
                sa_socket_event('A', available);
#ifdef SA_DELAY_PAYLOAD
                static long long bytes;
                if (bytes < 88200 && bytes + length >= 88200) {
                    sa_socket_event('X', 0);
                    nanosleep(&(struct timespec){0, 25000000}, NULL);
                }
                bytes += length;
#endif
'''
    lines[893] += r'''
    if (re->memblock && re->index == PA_PSTREAM_DESCRIPTOR_SIZE)
        sa_socket_event('B', l);
'''
    # 创建命令会在回调中注册播放连接，按入口状态配对，避免只记录返回。
    lines[1028] += "            int trace_control = p == sa_playback;\n"
    lines[1028] += "            if (trace_control) sa_socket_event('C', 0);\n"
    lines[1035] += "            if (trace_control) sa_socket_event('F', 0);\n"
    lines[1021] += "            sa_socket_event('E', re->index - PA_PSTREAM_DESCRIPTOR_SIZE);\n"
    return ''.join(lines)


if __name__ == '__main__':
    source = Path(sys.argv[1])
    if source.name == 'pstream.c':
        sys.stdout.write(socket_probe(source.read_bytes()))
    else:
        sys.stdout.write(generate(source.read_bytes()))
