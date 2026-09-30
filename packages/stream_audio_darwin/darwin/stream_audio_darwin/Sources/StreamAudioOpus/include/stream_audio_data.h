#ifndef STREAM_AUDIO_DATA_H
#define STREAM_AUDIO_DATA_H
#include <stdint.h>
#include <stddef.h>
#define SA_DATA_API __attribute__((visibility("default"), used))
// One bounded, unpublished-to-platform payload per player. IDs never repeat.
SA_DATA_API int64_t sa_data_owner_create(void);
SA_DATA_API void sa_data_owner_destroy(int64_t owner);
SA_DATA_API void *sa_data_allocate(int32_t size);
SA_DATA_API void sa_data_free(void *bytes);
// Consumes bytes on BOTH success and failure. Positive token, or zero on error.
SA_DATA_API int64_t sa_data_publish(int64_t owner, void *bytes, int32_t size);
SA_DATA_API void sa_data_drop(int64_t owner, int64_t token);
// Transfers ownership to native caller. Unknown/stale tokens return NULL.
void *sa_data_take(int64_t owner, int64_t token, int32_t *size);
#endif
