#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include "stream_audio_opus.h"
// Handle ownership is confined to the codec worker. No pointer crosses Dart.
typedef struct { void *decoder; int channels; int16_t pcm[5760 * 2]; } Context;
JNIEXPORT jlong JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeOpus_create(JNIEnv *env, jobject self, jint channels) {
    (void)env; (void)self;
    if (channels != 1 && channels != 2) return 0;
    Context *context = calloc(1, sizeof(Context));
    if (!context) return 0;
    context->decoder = sa_opus_create(channels); context->channels = channels;
    if (!context->decoder) { free(context); return 0; }
    return (jlong)(intptr_t)context;
}
JNIEXPORT void JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeOpus_destroy(JNIEnv *env, jobject self, jlong handle) {
    (void)env; (void)self;
    Context *context = (Context *)(intptr_t)handle;
    if (context) { sa_opus_destroy(context->decoder); free(context); }
}
JNIEXPORT jbyteArray JNICALL Java_dev_streamaudio_stream_1audio_1android_NativeOpus_decode(JNIEnv *env, jobject self, jlong handle, jbyteArray packet) {
    (void)self;
    Context *context = (Context *)(intptr_t)handle;
    if (!context || !packet) return NULL;
    jsize size = (*env)->GetArrayLength(env, packet);
    if (size < 1 || size > 65536) return NULL;
    jbyte *input = (*env)->GetByteArrayElements(env, packet, NULL);
    if (!input) return NULL;
    int frames = sa_opus_decode(context->decoder, (uint8_t *)input, size, context->pcm);
    (*env)->ReleaseByteArrayElements(env, packet, input, JNI_ABORT);
    if (frames <= 0) return NULL;
    int bytes = frames * context->channels * 2;
    jbyteArray output = (*env)->NewByteArray(env, bytes);
    if (output) (*env)->SetByteArrayRegion(env, output, 0, bytes, (const jbyte *)context->pcm);
    return output;
}
