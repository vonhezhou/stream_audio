/* Deterministic synthetic raw packets for the native decoder probe. Not Ogg. */
#include <opus/opus.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    if (argc != 3 && argc != 4) return 2;
    int samples = argc == 4 ? atoi(argv[3]) : 960;
    if (samples != 120 && samples != 240 && samples != 480 && samples != 960 && samples != 1920 && samples != 2880 && samples != 5760) return 2;
    int encode_samples = samples == 5760 ? 2880 : samples;
    int channels = atoi(argv[1]);
    if (channels < 1 || channels > 2) return 2;
    int error;
    OpusEncoder *encoder = opus_encoder_create(48000, channels, OPUS_APPLICATION_AUDIO, &error);
    if (!encoder || error != OPUS_OK) return 1;
    FILE *out = fopen(argv[2], "wb");
    if (!out) return 1;
    opus_int16 pcm[2880 * 2];
    unsigned char packet[4000];
    for (int frame = 0; frame < 15; ++frame) {
        for (int i = 0; i < encode_samples; ++i)
            for (int c = 0; c < channels; ++c)
                pcm[i * channels + c] = (opus_int16)(3000 * sin(2 * 3.141592653589793 * (c ? 660 : 440) * (frame * encode_samples + i) / 48000));
        int bytes = opus_encode(encoder, pcm, encode_samples, packet, sizeof(packet));
        if (bytes < 0) return 1;
        if (samples == 5760) {
            // A valid 120ms packet assembled by the upstream repacketizer.
            OpusRepacketizer *rp = opus_repacketizer_create();
            unsigned char combined[8000];
            if (!rp || opus_repacketizer_cat(rp, packet, bytes) != OPUS_OK ||
                opus_repacketizer_cat(rp, packet, bytes) != OPUS_OK) return 1;
            bytes = opus_repacketizer_out(rp, combined, sizeof(combined));
            opus_repacketizer_destroy(rp);
            if (bytes < 0 || bytes > (int)sizeof(packet)) return 1;
            for (int i = 0; i < bytes; ++i) packet[i] = combined[i];
        }
        unsigned char length[2] = {(unsigned char)bytes, (unsigned char)(bytes >> 8)};
        if (fwrite(length, 1, 2, out) != 2 || fwrite(packet, 1, (size_t)bytes, out) != (size_t)bytes) return 1;
    }
    fclose(out); opus_encoder_destroy(encoder);
    return 0;
}
