#ifndef STREAM_AUDIO_OPUS_H
#define STREAM_AUDIO_OPUS_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
// Independent 48kHz mono/stereo decoder. No PLC/FEC, resampling or trim policy.
void *sa_opus_create(int channels);
void sa_opus_destroy(void *decoder);
// Output must hold 5760 samples per channel. Returns samples/channel or negative.
int sa_opus_decode(void *decoder, const uint8_t *packet, int bytes, int16_t *output);
#ifdef __cplusplus
}
#endif
#endif
