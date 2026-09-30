package dev.streamaudio.stream_audio_android

/** Native tickets are process-unique; player IDs are only engine-local. */
internal object NativeData {
    init { System.loadLibrary("stream_audio_opus") }
    external fun create(): Long
    external fun destroy(owner: Long)
    external fun take(owner: Long, token: Long, lengths: IntArray?): Array<ByteArray>?
}
