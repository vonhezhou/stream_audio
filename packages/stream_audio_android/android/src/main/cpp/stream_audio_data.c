#include "stream_audio_data.h"
#include <pthread.h>
#include <stdlib.h>

typedef struct Owner {
  int64_t id, token;
  void *bytes;
  int32_t size;
  struct Owner *next;
} Owner;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static Owner *owners;
static int64_t next_id = 1;
static int64_t next_token = 1;

int64_t sa_data_owner_create(void) {
  Owner *owner = calloc(1, sizeof(*owner));
  if (!owner) return 0;
  pthread_mutex_lock(&lock);
  if (next_id == INT64_MAX) {
    pthread_mutex_unlock(&lock); free(owner); return 0;
  }
  owner->id = next_id++;
  owner->next = owners;
  owners = owner;
  int64_t id = owner->id;
  pthread_mutex_unlock(&lock);
  return id;
}

void sa_data_owner_destroy(int64_t id) {
  pthread_mutex_lock(&lock);
  Owner **link = &owners;
  while (*link && (*link)->id != id) link = &(*link)->next;
  Owner *owner = *link;
  if (owner) *link = owner->next;
  pthread_mutex_unlock(&lock);
  if (owner) { free(owner->bytes); free(owner); }
}

void *sa_data_allocate(int32_t size) {
  return size > 0 && size <= 1048576 ? malloc((size_t)size) : NULL;
}
void sa_data_free(void *bytes) { free(bytes); }

int64_t sa_data_publish(int64_t id, void *bytes, int32_t size) {
  int64_t token = 0;
  pthread_mutex_lock(&lock);
  Owner *owner = owners;
  while (owner && owner->id != id) owner = owner->next;
  if (owner && !owner->bytes && bytes && size > 0 && size <= 1048576 && next_token < INT64_MAX) {
    token = next_token++;
    owner->bytes = bytes; owner->size = size; owner->token = token;
  }
  pthread_mutex_unlock(&lock);
  if (!token) free(bytes);
  return token;
}

void *sa_data_take(int64_t id, int64_t token, int32_t *size) {
  void *bytes = NULL;
  *size = 0;
  pthread_mutex_lock(&lock);
  Owner *owner = owners;
  while (owner && owner->id != id) owner = owner->next;
  if (owner && token > 0 && owner->token == token) {
    bytes = owner->bytes; *size = owner->size;
    owner->bytes = NULL; owner->size = 0; owner->token = 0;
  }
  pthread_mutex_unlock(&lock);
  return bytes;
}

void sa_data_drop(int64_t id, int64_t token) {
  int32_t size;
  free(sa_data_take(id, token, &size));
}
