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
  sa_ogg_notify notify;
  void *context;
  uint8_t *ring;
  int capacity, head, count, ended, cancelled, status;
  int frames, channels, delivered, batch_frames;
  int16_t output[5760 * 2];
  /* Only the decoder thread touches fields below. */
  ogg_sync_state sync;
  ogg_stream_state stream;
  int stream_ready, eos, input_seen, input_eof, adapter_error;
  int64_t packets;
  uint8_t page[PAGE_BYTES];
  int page_size, page_offset;
};

static int failure(sa_ogg *s, int status) {
  s->adapter_error = status;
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

/* Use libogg to enforce allocation budgets before opusfile can retain a large
 * metadata/audio packet. This preflight remains necessary because opusfile has
 * no public allocation-budget API. libogg owns sync/CRC/continuation recovery;
 * opusfile owns codec headers, holes and tail semantics. No parallel strict
 * sequence or truncation policy is imposed. Only one logical stream is selected. */
static int next_page(sa_ogg *s) {
  ogg_page page;
  for (;;) {
    int result = ogg_sync_pageout(&s->sync, &page);
    if (result < 0) continue; /* libogg discarded corrupt/unsynchronized bytes. */
    if (result > 0) {
      if (s->eos || ogg_page_version(&page)) return failure(s, SA_OGG_MALFORMED);
      if (!s->stream_ready) {
        if (ogg_stream_init(&s->stream, ogg_page_serialno(&page)))
          return failure(s, SA_OGG_NATIVE);
        s->stream_ready = 1;
      } else if (ogg_page_bos(&page)) return failure(s, SA_OGG_MALFORMED);
      if (ogg_page_serialno(&page) != s->stream.serialno)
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
        if (result < 0) continue; /* Packet hole, handled again by opusfile. */
        if (packet.bytes > (s->packets < 2 ? TAG_BYTES : AUDIO_BYTES))
          return failure(s, SA_OGG_LIMIT);
        s->packets++;
      }
      if (s->stream.body_fill - s->stream.body_returned >
          (s->packets < 2 ? TAG_BYTES : AUDIO_BYTES)) return failure(s, SA_OGG_LIMIT);
      s->eos = ogg_page_eos(&page) != 0;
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
      if (frames == OP_HOLE) continue; /* Mature decoder resumes at the next packet. */
      if (frames < 0) break;
      if (!frames) { status = s->input_eof ? SA_OGG_DONE : SA_OGG_MALFORMED; break; }
      int channels = op_channel_count(file, -1);
      if (channels < 1 || channels > 2) { status = SA_OGG_UNSUPPORTED; break; }
      pthread_mutex_lock(&s->mutex);
      /* Never wait to fill a batch. Only append to unread output after the
       * first poll and EOF, within the existing fixed-size PCM slot. */
      while (s->frames && !s->cancelled &&
             !(s->delivered && s->channels == channels && s->frames + frames <= s->batch_frames))
        pthread_cond_wait(&s->changed, &s->mutex);
      if (s->cancelled) { pthread_mutex_unlock(&s->mutex); break; }
      int notify = !s->frames;
      memcpy(s->output + s->frames * channels, pcm, (size_t)frames * channels * sizeof(*pcm));
      s->frames += frames;
      s->channels = channels;
      pthread_mutex_unlock(&s->mutex);
      if (notify && s->notify) s->notify(s->context);
    }
    op_free(file);
  } else if (!s->input_seen && s->input_eof) status = SA_OGG_DONE;
  if (s->adapter_error) status = s->adapter_error;
  if (s->stream_ready) ogg_stream_clear(&s->stream);
  ogg_sync_clear(&s->sync);
  pthread_mutex_lock(&s->mutex);
  s->status = s->cancelled ? SA_OGG_CANCELLED : status;
  pthread_cond_broadcast(&s->changed);
  pthread_mutex_unlock(&s->mutex);
  if (s->notify) s->notify(s->context);
  return NULL;
}

sa_ogg *sa_ogg_create(int capacity) {
  return sa_ogg_create_notifying(capacity, NULL, NULL);
}

sa_ogg *sa_ogg_create_notifying(int capacity, sa_ogg_notify notify, void *context) {
  if (capacity < 1 || capacity > 16 * 1024 * 1024) return NULL;
  sa_ogg *s = calloc(1, sizeof(*s));
  if (!s) return NULL;
  s->ring = malloc((size_t)capacity);
  if (!s->ring) { free(s); return NULL; }
  s->capacity = capacity;
  s->notify = notify;
  s->context = context;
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
  sa_ogg_end_batched(s, 0);
}

void sa_ogg_end_batched(sa_ogg *s, int max_frames) {
  if (!s) return;
  pthread_mutex_lock(&s->mutex);
  s->batch_frames = max_frames > 0 && max_frames <= 5760 ? max_frames : 0;
  s->ended = 1;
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
    s->delivered = 1;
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
