#ifdef CLIENT_LIBRARY
#include "../../packages/stream_audio_linux/linux/resample.c"
#else
// 仅供离线对照。每条流共用一个转换器，短读和请求边界不触发排空。
#include <libswresample/swresample.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

SwrContext *client_open(int rate) {
  AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
  SwrContext *s = NULL;
  if (swr_alloc_set_opts2(&s, &stereo, AV_SAMPLE_FMT_S16, 44100,
                          &stereo, AV_SAMPLE_FMT_S16, rate, 0, NULL) < 0 ||
      swr_init(s) < 0) {
    swr_free(&s);
    return NULL;
  }
  return s;
}

void client_close(SwrContext *s) { swr_free(&s); }

// 测试接口只转换完整的双声道帧。空输入时 limit 为最终时长尚缺的帧数。
int client_step(SwrContext *s, const uint8_t *src, int frames, uint8_t *dst, int limit) {
  static const uint8_t zeros[64 * 4] = {0};
  if (!frames) {
    src = zeros;
    frames = 64;
  }
  return swr_convert(s, &dst, limit, &src, frames);
}

int main(int argc, char **argv) {
  if (argc != 3 && argc != 4) return 2;
  int rate = argc == 4 ? atoi(argv[3]) : 48000;
  if (rate != 48000 && rate != 32000) return 2;
  int block = atoi(argv[1]);
  int bounded = !strcmp(argv[2], "bounded");
  if (block < 1 || block > 4096 || (!bounded && strcmp(argv[2], "flush"))) return 2;
  SwrContext *s = client_open(rate);
  if (!s) return 3;
  int16_t input[4096 * 2];
  // 固定与 Dart 探针的非对齐参考一致，避免栈布局改变对照结果。
  _Alignas(32) int16_t storage[4096 * 2 + 2];
  int16_t *output = storage + 2;
  const uint8_t *src = (const uint8_t *)input;
  uint8_t *dst = (uint8_t *)output;
  int64_t read_frames = 0, emitted = 0, first = 0, peak = 0;
  for (;;) {
    size_t bytes = fread(input, 1, 4 * block, stdin);
    if (ferror(stdin) || bytes % 4) return 4;
    if (!bytes) break;
    read_frames += bytes / 4;
    int n = client_step(s, src, bytes / 4, dst, 4096);
    if (n < 0 || fwrite(output, 4, n, stdout) != (size_t)n) return 5;
    emitted += n;
    if (n && !first) first = read_frames;
    int64_t lag = read_frames - emitted * rate / 44100;
    if (lag > peak) peak = lag;
  }
  // 以整条输入的时长为上限。补足滤波器右侧上下文，不能把它计为内容。
  int64_t target = (read_frames * 44100 + rate - 1) / rate;
  fprintf(stderr, "%lld %lld %lld\n", (long long)first, (long long)peak, (long long)emitted);
  for (;;) {
    int64_t left = target - emitted;
    if (bounded && !left) break;
    if (bounded && (left < 0 || left > 4096)) return 6;
    int n = bounded ? client_step(s, NULL, 0, dst, (int)left)
                    : swr_convert(s, &dst, 4096, NULL, 0);
    if (n < 0 || (bounded && !n)) return 7;
    if (!n) break;
    if (fwrite(output, 4, n, stdout) != (size_t)n) return 8;
    emitted += n;
  }
  client_close(s);
  return fflush(stdout) ? 9 : 0;
}
#endif
