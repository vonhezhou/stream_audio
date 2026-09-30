#include <jni.h>
#include <stdint.h>
#include "stream_audio_ogg.h"
#define SA_HANDLE(h) ((sa_ogg *)(intptr_t)(h))
JNIEXPORT jlong JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeOgg_create(JNIEnv *e, jclass c, jint capacity) {
  (void)e; (void)c; return (jlong)(intptr_t)sa_ogg_create(capacity);
}
JNIEXPORT jint JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeOgg_feed(JNIEnv *e, jclass c, jlong h, jbyteArray data, jint offset) {
  (void)c;
  if (!data) return SA_OGG_NATIVE;
  jsize size = (*e)->GetArrayLength(e, data);
  if (offset < 0 || offset > size) return SA_OGG_NATIVE;
  jbyte *bytes = (*e)->GetByteArrayElements(e, data, NULL);
  if (!bytes) return SA_OGG_NATIVE;
  int result = sa_ogg_feed(SA_HANDLE(h), (const uint8_t *)bytes + offset, size - offset);
  (*e)->ReleaseByteArrayElements(e, data, bytes, JNI_ABORT);
  return result;
}
JNIEXPORT jint JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeOgg_poll(JNIEnv *e, jclass c, jlong h, jbyteArray data, jintArray channels) {
  (void)c;
  if (!data || !channels || (*e)->GetArrayLength(e, data) < 23040 || (*e)->GetArrayLength(e, channels) < 1) return SA_OGG_NATIVE;
  int16_t pcm[5760 * 2];
  int count = 0;
  int result = sa_ogg_poll(SA_HANDLE(h), pcm, &count);
  if (result > 0) {
    jint value = count;
    (*e)->SetIntArrayRegion(e, channels, 0, 1, &value);
    (*e)->SetByteArrayRegion(e, data, 0, result * count * 2, (const jbyte *)pcm);
  }
  return result;
}
JNIEXPORT void JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeOgg_end(JNIEnv *e, jclass c, jlong h) {
  (void)e; (void)c; sa_ogg_end(SA_HANDLE(h));
}
JNIEXPORT void JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeOgg_destroy(JNIEnv *e, jclass c, jlong h) {
  (void)e; (void)c; sa_ogg_destroy(SA_HANDLE(h));
}
