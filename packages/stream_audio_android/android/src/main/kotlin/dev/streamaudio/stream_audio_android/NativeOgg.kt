package dev.streamaudio.stream_audio_android

/** Called only by the codec worker. Destroy cancels and joins the private reader. */
internal object NativeOgg {
    init { System.loadLibrary("stream_audio_opus") }
    external fun create(capacity: Int): Long
    external fun feed(handle: Long, data: ByteArray, offset: Int): Int
    external fun poll(handle: Long, pcm: ByteArray, channels: IntArray): Int
    external fun end(handle: Long)
    external fun destroy(handle: Long)
}
