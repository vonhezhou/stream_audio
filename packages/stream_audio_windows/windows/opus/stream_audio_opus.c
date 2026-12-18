#include "stream_audio_opus.h"
#include "opus.h"
void *sa_opus_create(int channels) {
    if (channels != 1 && channels != 2) return 0;
    int error = OPUS_OK;
    OpusDecoder *decoder = opus_decoder_create(48000, channels, &error);
    if (error != OPUS_OK) { if (decoder) opus_decoder_destroy(decoder); return 0; }
    return decoder;
}
void sa_opus_destroy(void *decoder) { if (decoder) opus_decoder_destroy(decoder); }
int sa_opus_decode(void *decoder, const uint8_t *packet, int bytes, int16_t *output) {
    // Empty input must not turn a malformed packet into packet-loss concealment.
    if (!decoder || !packet || !output || bytes <= 0 || bytes > 65536) return OPUS_BAD_ARG;
    return opus_decode(decoder, packet, bytes, output, 5760, 0);
}
