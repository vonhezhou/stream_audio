#include "stream_audio_ogg.h"
#include <opusfile.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define PAGE_BYTES 65307
#define TAG_BYTES 262144
#define AUDIO_BYTES 65536
#define FEED_BYTES 4096

struct sa_ogg {
  pthread_mutex_t mutex;
  pthread_cond_t changed;
  pthread_t worker;
  uint8_t *ring;
  int capacity, head, count, ended, cancelled, status;
  int frames, channels;
  int16_t output[5760 * 2];
  /* Only the decoder thread touches fields below. */
  ogg_sync_state sync;
  ogg_stream_state stream;
  int stream_ready, eos, input_seen, input_eof, strict_error;
  uint32_t page_number;
  int64_t packets;
  uint8_t page[PAGE_BYTES];
  int page_size, page_offset;
};

static int failure(sa_ogg *s, int status) {
  s->strict_error = status;
  return -1;
}

/* Blocking read occurs only on the private worker. Both EOF and cancellation
 * wake it. Never return a temporary zero-byte read to opusfile. */
static int ring_read(sa_ogg *s, char *data, int size) {
  pthread_mutex_lock(&s->mutex);
  while (!s->count && !s->ended && !s->cancelled)
    pthread_cond_wait(&s->changed, &s->mutex);
  if (s->cancelled) { pthread_mutex_unlock(&s->mutex); return -1; }
  if (size > s->count) size = s->count;
  int first = s->capacity - s->head;
  if (first > size) first = size;
  memcpy(data, s->ring + s->head, (size_t)first);
  memcpy(data + first, s->ring, (size_t)(size - first));
  s->head = (s->head + size) % s->capacity;
  s->count -= size;
  pthread_cond_broadcast(&s->changed);
  pthread_mutex_unlock(&s->mutex);
  return size;
}

/* Validate with libogg before exposing a page to opusfile. This second parser
 * enforces strict EOF/CRC/sequence policy and caps cross-page packet retention;
 * opusfile otherwise tolerates some truncation/re-sync and allocates metadata.
 * No Ogg lacing or Opus frame parser is implemented here. */
static int next_page(sa_ogg *s) {
  ogg_page page;
  for (;;) {
    int result = ogg_sync_pageout(&s->sync, &page);
    if (result < 0) return failure(s, SA_OGG_MALFORMED);
    if (result > 0) {
      if (s->eos || ogg_page_version(&page)) return failure(s, SA_OGG_MALFORMED);
      if (!s->stream_ready) {
        if (!ogg_page_bos(&page) || ogg_page_continued(&page))
          return failure(s, SA_OGG_MALFORMED);
        if (ogg_stream_init(&s->stream, ogg_page_serialno(&page)))
          return failure(s, SA_OGG_NATIVE);
        s->stream_ready = 1;
      } else if (ogg_page_bos(&page)) return failure(s, SA_OGG_MALFORMED);
      if (ogg_page_serialno(&page) != s->stream.serialno ||
          (uint32_t)ogg_page_pageno(&page) != s->page_number++)
        return failure(s, SA_OGG_MALFORMED);
      int partial = s->stream.lacing_fill != s->stream.lacing_returned;
      if (!!ogg_page_continued(&page) != partial)
        return failure(s, SA_OGG_MALFORMED);
      long retained = s->stream.body_fill - s->stream.body_returned;
      int limit = s->packets < 2 ? TAG_BYTES : AUDIO_BYTES;
      /* Allow one page of lookahead; a completed packet is checked below.
       * Lacing can grow on zero-byte packets too, hence a separate cap. */
      if (retained + page.body_len > limit + PAGE_BYTES ||
          s->stream.lacing_fill - s->stream.lacing_returned > 2048)
        return failure(s, SA_OGG_LIMIT);
      if (ogg_stream_pagein(&s->stream, &page)) return failure(s, SA_OGG_NATIVE);
      ogg_packet packet;
      while ((result = ogg_stream_packetout(&s->stream, &packet)) != 0) {
        if (result < 0) return failure(s, SA_OGG_MALFORMED);
        if (packet.bytes > (s->packets < 2 ? TAG_BYTES : AUDIO_BYTES))
          return failure(s, SA_OGG_LIMIT);
        if (s->packets == 0) {
          OpusHead header;
          if (opus_head_parse(&header, packet.packet, (size_t)packet.bytes))
            return failure(s, SA_OGG_MALFORMED);
          if (header.mapping_family != 0 || header.channel_count < 1 || header.channel_count > 2)
            return failure(s, SA_OGG_UNSUPPORTED);
        }
        s->packets++;
      }
      if (s->stream.body_fill - s->stream.body_returned >
          (s->packets < 2 ? TAG_BYTES : AUDIO_BYTES)) return failure(s, SA_OGG_LIMIT);
      s->eos = ogg_page_eos(&page) != 0;
      if (s->eos && (s->packets < 3 || s->stream.lacing_fill != s->stream.lacing_returned))
        return failure(s, SA_OGG_MALFORMED);
      s->page_size = (int)(page.header_len + page.body_len);
      if (s->page_size > PAGE_BYTES) return failure(s, SA_OGG_MALFORMED);
      memcpy(s->page, page.header, (size_t)page.header_len);
      memcpy(s->page + page.header_len, page.body, (size_t)page.body_len);
      s->page_offset = 0;
      return 1;
    }
    char *buffer = ogg_sync_buffer(&s->sync, FEED_BYTES);
    if (!buffer) return failure(s, SA_OGG_NATIVE);
    int bytes = ring_read(s, buffer, FEED_BYTES);
    if (bytes < 0) return failure(s, SA_OGG_CANCELLED);
    if (!bytes) {
      if (s->sync.fill != s->sync.returned || (s->input_seen && !s->eos))
        return failure(s, SA_OGG_MALFORMED);
      s->input_eof = 1;
      return 0;
    }
    s->input_seen = 1;
    if (ogg_sync_wrote(&s->sync, bytes)) return failure(s, SA_OGG_NATIVE);
  }
}

static int read_callback(void *opaque, unsigned char *data, int size) {
  sa_ogg *s = opaque;
  if (size <= 0) return 0;
  if (s->page_offset == s->page_size) {
    int result = next_page(s);
    if (result <= 0) return result;
  }
  int count = s->page_size - s->page_offset;
  if (count > size) count = size;
  memcpy(data, s->page + s->page_offset, (size_t)count);
  s->page_offset += count;
  return count;
}

static void *decode_worker(void *opaque) {
  sa_ogg *s = opaque;
  const OpusFileCallbacks callbacks = {read_callback, NULL, NULL, NULL};
  int error = 0, status = SA_OGG_MALFORMED;
  OggOpusFile *file = op_open_callbacks(s, &callbacks, NULL, 0, &error);
  if (file) {
    /* Stable diagnostics across chunking: disable randomized integer dither. */
    op_set_dither_enabled(file, 0);
    int16_t pcm[5760 * 2];
    for (;;) {
      int frames = op_read(file, pcm, 5760 * 2, NULL);
      if (frames < 0) break;
      if (!frames) { status = s->input_eof ? SA_OGG_DONE : SA_OGG_MALFORMED; break; }
      int channels = op_channel_count(file, -1);
      if (channels < 1 || channels > 2) { status = SA_OGG_UNSUPPORTED; break; }
      pthread_mutex_lock(&s->mutex);
      while (s->frames && !s->cancelled) pthread_cond_wait(&s->changed, &s->mutex);
      if (s->cancelled) { pthread_mutex_unlock(&s->mutex); break; }
      memcpy(s->output, pcm, (size_t)frames * channels * sizeof(*pcm));
      s->frames = frames;
      s->channels = channels;
      pthread_mutex_unlock(&s->mutex);
    }
    op_free(file);
  } else if (!s->input_seen && s->input_eof) status = SA_OGG_DONE;
  if (s->strict_error) status = s->strict_error;
  if (s->stream_ready) ogg_stream_clear(&s->stream);
  ogg_sync_clear(&s->sync);
  pthread_mutex_lock(&s->mutex);
  s->status = s->cancelled ? SA_OGG_CANCELLED : status;
  pthread_cond_broadcast(&s->changed);
  pthread_mutex_unlock(&s->mutex);
  return NULL;
}

sa_ogg *sa_ogg_create(int capacity) {
  if (capacity < 1 || capacity > 16 * 1024 * 1024) return NULL;
  sa_ogg *s = calloc(1, sizeof(*s));
  if (!s) return NULL;
  s->ring = malloc((size_t)capacity);
  if (!s->ring) { free(s); return NULL; }
  s->capacity = capacity;
  if (pthread_mutex_init(&s->mutex, NULL)) { free(s->ring); free(s); return NULL; }
  if (pthread_cond_init(&s->changed, NULL)) {
    pthread_mutex_destroy(&s->mutex); free(s->ring); free(s); return NULL;
  }
  ogg_sync_init(&s->sync);
  if (pthread_create(&s->worker, NULL, decode_worker, s)) {
    ogg_sync_clear(&s->sync); pthread_cond_destroy(&s->changed);
    pthread_mutex_destroy(&s->mutex); free(s->ring); free(s); return NULL;
  }
  return s;
}

int sa_ogg_feed(sa_ogg *s, const uint8_t *data, int count) {
  if (!s || count < 0 || (!data && count)) return SA_OGG_NATIVE;
  pthread_mutex_lock(&s->mutex);
  int result = s->cancelled ? SA_OGG_CANCELLED : s->status;
  if (!result && s->ended) result = SA_OGG_DONE;
  if (!result && count) {
    if (count > s->capacity - s->count) count = s->capacity - s->count;
    int tail = (s->head + s->count) % s->capacity;
    int first = s->capacity - tail;
    if (first > count) first = count;
    memcpy(s->ring + tail, data, (size_t)first);
    memcpy(s->ring, data + first, (size_t)(count - first));
    s->count += count;
    result = count;
    pthread_cond_broadcast(&s->changed);
  }
  pthread_mutex_unlock(&s->mutex);
  return result;
}

void sa_ogg_end(sa_ogg *s) {
  if (!s) return;
  pthread_mutex_lock(&s->mutex); s->ended = 1;
  pthread_cond_broadcast(&s->changed); pthread_mutex_unlock(&s->mutex);
}

int sa_ogg_poll(sa_ogg *s, int16_t *pcm, int *channels) {
  if (!s || !pcm || !channels) return SA_OGG_NATIVE;
  pthread_mutex_lock(&s->mutex);
  int result = s->cancelled ? SA_OGG_CANCELLED : s->status;
  if (!s->cancelled && s->frames && (s->status == 0 || s->status == SA_OGG_DONE)) {
    result = s->frames;
    *channels = s->channels;
    memcpy(pcm, s->output, (size_t)s->frames * s->channels * sizeof(*pcm));
    s->frames = 0;
    pthread_cond_broadcast(&s->changed);
  }
  pthread_mutex_unlock(&s->mutex);
  return result;
}

void sa_ogg_cancel(sa_ogg *s) {
  if (!s) return;
  pthread_mutex_lock(&s->mutex); s->cancelled = 1;
  pthread_cond_broadcast(&s->changed); pthread_mutex_unlock(&s->mutex);
}
void sa_ogg_destroy(sa_ogg *s) {
  if (!s) return;
  sa_ogg_cancel(s);
  pthread_join(s->worker, NULL);
  pthread_cond_destroy(&s->changed); pthread_mutex_destroy(&s->mutex);
  free(s->ring); free(s);
}
