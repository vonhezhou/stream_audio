#include "stream_audio_ogg.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
  if (argc != 3) return 2;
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
  sa_ogg *stream = sa_ogg_create(8192);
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
      sa_ogg_end(stream);
    }
    result = sa_ogg_poll(stream, pcm, &channels);
    if (result < 0) break;
    if (result > 0) {
      frames += result;
      uint8_t *bytes = (uint8_t *)pcm;
      for (int i = 0; i < result * channels * 2; i++) hash = (hash ^ bytes[i]) * 16777619u;
    }
    if (result == 0) usleep(100);
  }
  assert(result < 0);
  sa_ogg_destroy(stream);
  /* Cancellation wakes both an empty read and a decoder blocked on output. */
  for (int i = 0; i < 30; i++) {
    stream = sa_ogg_create(8192);
    assert(stream);
    if (i & 1) { sa_ogg_feed(stream, data, size < 8192 ? (int)size : 8192); sa_ogg_end(stream); }
    usleep(1000);
    sa_ogg_cancel(stream);
    assert(sa_ogg_poll(stream, pcm, &channels) == SA_OGG_CANCELLED);
    sa_ogg_destroy(stream);
  }
  free(data);
  printf("{\"status\":%d,\"frames\":%ld,\"channels\":%d,\"hash\":%u}\n", result, frames, channels, hash);
  return 0;
}
