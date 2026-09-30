package dev.streamaudio.stream_audio_android

/** Calls are confined to one output's codec worker; dispose releases its handle. */
internal object NativeOpus {
    init { System.loadLibrary("stream_audio_opus") }
    external fun create(channels: Int): Long
    external fun decode(handle: Long, packet: ByteArray): ByteArray?
    external fun destroy(handle: Long)
}
