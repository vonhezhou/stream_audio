// 32/48 kHz 双声道到 44.1 kHz。分平面输出后交错，避免目标地址对齐影响舍入。
#include <libswresample/swresample.h>
#include <stdint.h>
#include <string.h>

SwrContext *sa_resample_open_rate(int rate) {
  if (rate != 32000 && rate != 48000) return NULL;
  AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
  SwrContext *s = NULL;
  if (swr_alloc_set_opts2(&s, &stereo, AV_SAMPLE_FMT_S16P, 44100,
                          &stereo, AV_SAMPLE_FMT_S16, rate, 0, NULL) < 0 ||
      swr_init(s) < 0) {
    swr_free(&s);
    return NULL;
  }
  return s;
}

void sa_resample_close(SwrContext *s) { swr_free(&s); }

// 只转换完整的双声道帧。空输入时 limit 为最终时长尚缺的帧数。
int sa_resample_step(SwrContext *s, const uint8_t *src, int frames, uint8_t *dst, int limit) {
  static const uint8_t zeros[64 * 4] = {0};
  if (!s || !dst || frames < 0 || frames > 4096 || (frames && !src)) return -1;
  if (!frames) {
    src = zeros;
    frames = 64;
  }
  if (limit < 1 || limit > 4096) return -1;
  int16_t left[4096], right[4096];
  uint8_t *planes[] = {(uint8_t *)left, (uint8_t *)right};
  int n = swr_convert(s, planes, limit, &src, frames);
  for (int i = 0; i < n; ++i) {
    memcpy(dst + 4 * i, &left[i], 2);
    memcpy(dst + 4 * i + 2, &right[i], 2);
  }
  return n;
}
