/* Host-only libogg push-parser probe. Does not implement Opus trimming/decoding. */
#include <ogg/ogg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
  if (argc != 3) return 2;
  long chunk = strtol(argv[2], NULL, 10);
  if (chunk < 1 || chunk > 8192) return 2;
  FILE *file = fopen(argv[1], "rb");
  if (!file) return 2;
  ogg_sync_state sync;
  ogg_stream_state stream;
  ogg_page page;
  ogg_packet packet;
  int initialized = 0, eos = 0, pages = 0, packets = 0;
  long next_page = 0, peak_sync = 0, peak_body = 0, peak_lacing = 0;
  int64_t granule = -1;
  uint32_t hash = 2166136261u;
  const char *status = "complete";
  if (ogg_sync_init(&sync)) { fclose(file); return 2; }
  for (;;) {
    /* Bound each feed and drain all pages/packets before accepting more. */
    char *buffer = ogg_sync_buffer(&sync, chunk);
    if (!buffer) { status = "allocation"; break; }
    size_t count = fread(buffer, 1, (size_t)chunk, file);
    if (ferror(file)) { status = "read_error"; break; }
    if (ogg_sync_wrote(&sync, (long)count)) { status = "allocation"; break; }
    if (sync.storage > peak_sync) peak_sync = sync.storage;
    int result;
    while ((result = ogg_sync_pageout(&sync, &page)) != 0) {
      if (result < 0) { status = "sync_loss"; goto done; }
      if (eos) { status = "trailing_stream"; goto done; }
      if (!initialized) {
        if (!ogg_page_bos(&page) || ogg_page_continued(&page)) {
          status = "missing_bos"; goto done;
        }
        if (ogg_stream_init(&stream, ogg_page_serialno(&page))) {
          status = "allocation"; goto done;
        }
        initialized = 1;
      }
      if (ogg_page_serialno(&page) != stream.serialno ||
          ogg_page_pageno(&page) != next_page++) {
        status = "sequence"; goto done;
      }
      /* Prototype retention policy, not a published Ogg format restriction.
         Check BEFORE libogg can grow a continued packet across many pages. */
      if (stream.body_fill - stream.body_returned + page.body_len > 262144 ||
          stream.lacing_fill - stream.lacing_returned > 2048) {
        status = "retention_limit"; goto done;
      }
      if (ogg_stream_pagein(&stream, &page)) { status = "page_error"; goto done; }
      if (stream.body_storage > peak_body) peak_body = stream.body_storage;
      if (stream.lacing_storage > peak_lacing) peak_lacing = stream.lacing_storage;
      pages++;
      granule = ogg_page_granulepos(&page);
      while ((result = ogg_stream_packetout(&stream, &packet)) != 0) {
        if (result < 0) { status = "packet_hole"; goto done; }
        packets++;
        for (long i = 0; i < packet.bytes; ++i) hash = (hash ^ packet.packet[i]) * 16777619u;
      }
      eos = ogg_page_eos(&page) != 0;
    }
    if (!count) {
      if (!initialized || !eos || sync.fill != sync.returned ||
          stream.lacing_fill != stream.lacing_returned) status = "truncated";
      break;
    }
  }
done:
  printf("{\"status\":\"%s\",\"pages\":%d,\"packets\":%d,\"packetHash\":%u,"
         "\"lastGranule\":%lld,\"peakSyncStorage\":%ld,\"peakBodyStorage\":%ld,"
         "\"peakLacingEntries\":%ld}\n", status, pages, packets, hash,
         (long long)granule, peak_sync, peak_body, peak_lacing);
  if (initialized) ogg_stream_clear(&stream);
  ogg_sync_clear(&sync);
  fclose(file);
  return 0;
}
