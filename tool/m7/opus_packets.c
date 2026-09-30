/* Deterministic synthetic raw packets for the native decoder probe. Not Ogg. */
#include <opus/opus.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    if (argc != 3) return 2;
    int channels = atoi(argv[1]);
    if (channels < 1 || channels > 2) return 2;
    int error;
    OpusEncoder *encoder = opus_encoder_create(48000, channels, OPUS_APPLICATION_AUDIO, &error);
    if (!encoder || error != OPUS_OK) return 1;
    FILE *out = fopen(argv[2], "wb");
    if (!out) return 1;
    opus_int16 pcm[960 * 2];
    unsigned char packet[4000];
    for (int frame = 0; frame < 15; ++frame) {
        for (int i = 0; i < 960; ++i)
            for (int c = 0; c < channels; ++c)
                pcm[i * channels + c] = (opus_int16)(3000 * sin(2 * 3.141592653589793 * (c ? 660 : 440) * (frame * 960 + i) / 48000));
        int bytes = opus_encode(encoder, pcm, 960, packet, sizeof(packet));
        if (bytes < 0) return 1;
        unsigned char length[2] = {(unsigned char)bytes, (unsigned char)(bytes >> 8)};
        if (fwrite(length, 1, 2, out) != 2 || fwrite(packet, 1, (size_t)bytes, out) != (size_t)bytes) return 1;
    }
    fclose(out); opus_encoder_destroy(encoder);
    return 0;
}
