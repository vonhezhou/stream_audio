#include <jni.h>
#include <stdlib.h>
#include "stream_audio_data.h"

JNIEXPORT jlong JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeData_create(JNIEnv *env, jobject self) {
  (void)env; (void)self; return sa_data_owner_create();
}
JNIEXPORT void JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeData_destroy(JNIEnv *env, jobject self, jlong owner) {
  (void)env; (void)self; sa_data_owner_destroy(owner);
}
JNIEXPORT jobjectArray JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeData_take(JNIEnv *env, jobject self, jlong owner, jlong token, jintArray lengths) {
  (void)self;
  int32_t size = 0;
  unsigned char *bytes = sa_data_take(owner, token, &size);
  if (!bytes) return NULL;
  jint sizes[1024];
  jsize count = lengths ? (*env)->GetArrayLength(env, lengths) : 1;
  jobjectArray result = NULL;
  if (count < 1 || count > 1024) goto done;
  if (lengths) (*env)->GetIntArrayRegion(env, lengths, 0, count, sizes);
  else sizes[0] = size;
  if ((*env)->ExceptionCheck(env)) goto done;
  int32_t sum = 0;
  for (jsize i = 0; i < count; i++) {
    if (sizes[i] <= 0 || sizes[i] > size - sum) goto done;
    sum += sizes[i];
  }
  if (sum != size) goto done;
  jclass byte_array = (*env)->FindClass(env, "[B");
  if (!byte_array) goto done;
  result = (*env)->NewObjectArray(env, count, byte_array, NULL);
  (*env)->DeleteLocalRef(env, byte_array);
  if (!result) goto done;
  int32_t offset = 0;
  for (jsize i = 0; i < count; i++) {
    jbyteArray packet = (*env)->NewByteArray(env, sizes[i]);
    if (!packet) { result = NULL; goto done; }
    (*env)->SetByteArrayRegion(env, packet, 0, sizes[i], (const jbyte *)bytes + offset);
    (*env)->SetObjectArrayElement(env, result, i, packet);
    (*env)->DeleteLocalRef(env, packet);
    if ((*env)->ExceptionCheck(env)) { result = NULL; goto done; }
    offset += sizes[i];
  }
done:
  sa_data_free(bytes);
  return result;
}
