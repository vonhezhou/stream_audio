#include "stream_audio_ogg.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>

/* Only the worker writes. Read after destroy joins it. */
static void count_ready(void *context) {
  (*(int *)context)++;
}

int main(int argc, char **argv) {
  if (argc != 3 && argc != 4) return 2;
  int limit = argc == 4 ? atoi(argv[3]) : 0;
  int first = 0, peak = 0;
  int chunk = atoi(argv[2]);
  if (chunk < 1 || chunk > 8192) return 2;
  FILE *file = fopen(argv[1], "rb");
  if (!file) return 2;
  fseek(file, 0, SEEK_END);
  long size = ftell(file);
  rewind(file);
  uint8_t *data = malloc((size_t)size + 1);
  assert(data && fread(data, 1, (size_t)size, file) == (size_t)size);
  fclose(file);
  int signals = 0, blocks = 0;
  sa_ogg *stream = sa_ogg_create_notifying(8192, count_ready, &signals);
  assert(stream);
  long offset = 0, frames = 0;
  int ended = 0, channels = 0, result = 0;
  int16_t pcm[5760 * 2];
  uint32_t hash = 2166136261u;
  time_t start = time(NULL);
  while (time(NULL) - start < 15) {
    if (offset < size) {
      int count = size - offset < chunk ? (int)(size - offset) : chunk;
      int accepted = sa_ogg_feed(stream, data + offset, count);
      if (accepted < 0) { result = accepted; break; }
      offset += accepted;
    } else if (!ended) {
      /* Temporary starvation after all data must not complete before end(). */
      usleep(20000);
      ended = 1;
      sa_ogg_end_batched(stream, limit);
    }
    result = sa_ogg_poll(stream, pcm, &channels);
    if (result < 0) break;
    if (result > 0) {
      if (!blocks) first = result;
      if (result > peak) peak = result;
      blocks++;
      if (argc == 4) usleep(3000); /* Simulate a slow consumer. */
      frames += result;
      uint8_t *bytes = (uint8_t *)pcm;
      for (int i = 0; i < result * channels * 2; i++) hash = (hash ^ bytes[i]) * 16777619u;
    }
    if (result == 0) usleep(100);
  }
  assert(result < 0);
  sa_ogg_destroy(stream);
  assert(signals >= blocks + 1);
  if (result == SA_OGG_DONE) assert(signals == blocks + 1);
  /* Cancellation wakes both an empty read and a decoder blocked on output. */
  for (int i = 0; i < 30; i++) {
    signals = 0;
    stream = (i & 2) ? sa_ogg_create(8192)
                     : sa_ogg_create_notifying(8192, count_ready, &signals);
    assert(stream);
    if (i & 1) { sa_ogg_feed(stream, data, size < 8192 ? (int)size : 8192); sa_ogg_end_batched(stream, limit); }
    usleep(1000);
    sa_ogg_cancel(stream);
    assert(sa_ogg_poll(stream, pcm, &channels) == SA_OGG_CANCELLED);
    sa_ogg_destroy(stream);
    if (!(i & 2)) assert(signals == 1 || signals == 2);
  }
  free(data);
  if (argc == 4) printf("{\"first\":%d,\"peak\":%d,\"blocks\":%d,", first, peak, blocks);
  else putchar('{');
  printf("\"status\":%d,\"frames\":%ld,\"channels\":%d,\"hash\":%u}\n", result, frames, channels, hash);
  return 0;
}
