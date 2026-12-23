#ifndef STREAM_AUDIO_OGG_H
#define STREAM_AUDIO_OGG_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Internal native API: mono/stereo, fixed 48kHz s16 output.
 * One caller owns feed/poll/end/destroy. cancel may run concurrently; destroy
 * requires exclusive ownership and joins the decoder worker (never call on UI).
 * feed copies accepted bytes; poll copies at most 5760*2 int16 samples.
 * The input ring is bounded by capacity; library/parser/output overhead is
 * separately bounded, not included in that caller-supplied capacity. */
typedef struct sa_ogg sa_ogg;
enum { SA_OGG_WAIT = 0, SA_OGG_DONE = -1, SA_OGG_MALFORMED = -2,
       SA_OGG_UNSUPPORTED = -3, SA_OGG_LIMIT = -4, SA_OGG_CANCELLED = -5,
       SA_OGG_NATIVE = -6 };
sa_ogg *sa_ogg_create(int capacity);
/* Worker signals each PCM block and terminal status outside the mutex.
 * Only schedule asynchronous work here. Context must live until destroy returns. */
typedef void (*sa_ogg_notify)(void *context);
sa_ogg *sa_ogg_create_notifying(int capacity, sa_ogg_notify notify, void *context);
/* Returns accepted bytes, 0 for backpressure, or a negative terminal status. */
int sa_ogg_feed(sa_ogg *, const uint8_t *, int count);
void sa_ogg_end(sa_ogg *);
/* Like end, but allow combining unread PCM after the first poll. Values
 * outside 1..5760 disable merging. Individual packets are never split. */
void sa_ogg_end_batched(sa_ogg *, int max_frames);
/* Positive frames/channel, 0 waiting, or negative terminal status. */
int sa_ogg_poll(sa_ogg *, int16_t *pcm, int *channels);
void sa_ogg_cancel(sa_ogg *);
void sa_ogg_destroy(sa_ogg *);
#ifdef __cplusplus
}
#endif
#endif
