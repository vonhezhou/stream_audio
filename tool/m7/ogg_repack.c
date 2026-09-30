/* Test fixture mutations using libogg for every page, packet boundary and CRC. */
#include <ogg/ogg.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static void flush(ogg_stream_state *out, FILE *file) {
  ogg_page page;
  while (ogg_stream_flush(out, &page)) {
    assert(fwrite(page.header, 1, page.header_len, file) == (size_t)page.header_len);
    assert(fwrite(page.body, 1, page.body_len, file) == (size_t)page.body_len);
  }
}
int main(int argc, char **argv) {
  if (argc != 4) return 2;
  FILE *in = fopen(argv[1], "rb"), *out = fopen(argv[2], "wb");
  assert(in && out);
  ogg_sync_state sync;
  ogg_stream_state source, target;
  ogg_sync_init(&sync);
  ogg_stream_init(&target, 7);
  int ready = 0, packet_no = 0;
  ogg_page page;
  for (;;) {
    char *buffer = ogg_sync_buffer(&sync, 4096);
    size_t count = fread(buffer, 1, 4096, in);
    assert(!ferror(in));
    ogg_sync_wrote(&sync, count);
    if (!count) break;
    while (ogg_sync_pageout(&sync, &page) == 1) {
      if (!ready) { ogg_stream_init(&source, ogg_page_serialno(&page)); ready = 1; }
      assert(!ogg_stream_pagein(&source, &page));
      ogg_packet packet;
      while (ogg_stream_packetout(&source, &packet) == 1) {
        unsigned char *replacement = NULL;
        if (packet_no == 0 && !strcmp(argv[3], "mapping1")) {
          assert(packet.bytes == 19);
          int channels = packet.packet[9];
          assert(channels == 1 || channels == 2);
          replacement = calloc(1, 21 + channels); assert(replacement);
          memcpy(replacement, packet.packet, 19);
          replacement[18] = 1; replacement[19] = 1;
          replacement[20] = channels == 2;
          for (int i = 0; i < channels; i++) replacement[21 + i] = i;
          packet.packet = replacement; packet.bytes = 21 + channels;
        } else if (packet_no == 1 && !strncmp(argv[3], "tags", 4)) {
          int size = atoi(argv[3] + 4);
          assert(size >= 16);
          replacement = calloc(1, size);
          assert(replacement);
          memcpy(replacement, "OpusTags", 8);
          packet.packet = replacement;
          packet.bytes = size;
        } else if (packet_no == 2 && !strcmp(argv[3], "largeAudio")) {
          replacement = calloc(1, 70000); assert(replacement);
          packet.packet = replacement; packet.bytes = 70000;
        }
        if (!strcmp(argv[3], "noEos")) packet.e_o_s = 0;
        assert(!ogg_stream_packetin(&target, &packet));
        /* Keep audio grouped so granule positions remain attached to the same
         * last packet; flush headers immediately, audio on its source page. */
        if (packet_no < 2) flush(&target, out);
        free(replacement);
        packet_no++;
      }
      flush(&target, out);
    }
  }
  if (ready) ogg_stream_clear(&source);
  ogg_stream_clear(&target); ogg_sync_clear(&sync);
  fclose(in); fclose(out);
  return 0;
}
