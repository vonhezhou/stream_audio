// Host sanitizer check for the production C wrapper, using real packet fixtures.
#include "stream_audio_opus.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    assert(argc == 3);
    int channels = atoi(argv[2]);
    assert(sa_opus_create(0) == NULL);
    for (int round = 0; round < 30; ++round) {
        FILE *file = fopen(argv[1], "rb"); assert(file);
        void *decoder = sa_opus_create(channels); assert(decoder);
        int16_t pcm[5760 * 2];
        int total = 0;
        unsigned char length[2], packet[65536];
        assert(sa_opus_decode(decoder, packet, 0, pcm) < 0);
        while (fread(length, 1, 2, file) == 2) {
            int size = length[0] | length[1] << 8;
            assert(size > 0 && fread(packet, 1, (size_t)size, file) == (size_t)size);
            int frames = sa_opus_decode(decoder, packet, size, pcm);
            assert(frames > 0 && frames <= 5760);
            total += frames;
        }
        assert(total > 0);
        packet[0] = 3;
        assert(sa_opus_decode(decoder, packet, 1, pcm) < 0);
        sa_opus_destroy(decoder); sa_opus_destroy(NULL); fclose(file);
    }
    puts("30 decoder create/decode/bad-packet/destroy rounds passed");
}
