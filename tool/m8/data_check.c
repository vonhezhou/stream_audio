#include "stream_audio_data.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>

static void *publish_race(void *arg) {
  int64_t owner = *(int64_t *)arg;
  unsigned char *bytes = sa_data_allocate(1048576);
  assert(bytes);
  memset(bytes, 0x5a, 1048576);
  int64_t token = sa_data_publish(owner, bytes, 1048576);
  // May have been closed before publication, after it, or during take.
  sa_data_drop(owner, token);
  return NULL;
}

int main(void) {
  assert(!sa_data_allocate(0));
  assert(!sa_data_allocate(-1));
  assert(!sa_data_allocate(1048577));
  for (int round = 0; round < 1000; round++) {
    int64_t a = sa_data_owner_create(), b = sa_data_owner_create();
    assert(a > 0 && b > a);
    unsigned char *bytes = sa_data_allocate(17);
    for (int i = 0; i < 17; i++) bytes[i] = (unsigned char)i;
    int64_t token = sa_data_publish(a, bytes, 17);
    assert(token > 0);
    assert(!sa_data_publish(a, sa_data_allocate(1), 1));
    int32_t size;
    assert(!sa_data_take(b, token, &size) && size == 0);
    sa_data_drop(a, token + 1);
    unsigned char *owned = sa_data_take(a, token, &size);
    assert(owned && size == 17);
    sa_data_owner_destroy(a);
    for (int i = 0; i < 17; i++) assert(owned[i] == i);
    sa_data_free(owned);
    assert(!sa_data_take(a, token, &size));
    assert(!sa_data_publish(a, sa_data_allocate(1), 1));
    int64_t newer = sa_data_publish(b, sa_data_allocate(1), 1);
    assert(newer > token);
    sa_data_drop(b, token);
    assert(!sa_data_publish(b, sa_data_allocate(1), 1));
    sa_data_owner_destroy(b); // Frees an undelivered payload.
    sa_data_owner_destroy(b);
    int64_t racing = sa_data_owner_create();
    pthread_t worker;
    assert(!pthread_create(&worker, NULL, publish_race, &racing));
    sa_data_owner_destroy(racing);
    assert(!pthread_join(worker, NULL));
  }
  puts("1000 ownership/isolation/limit/replay rounds and 1000 detach races passed");
}
