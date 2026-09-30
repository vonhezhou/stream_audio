package dev.streamaudio.stream_audio_android

internal class StreamFailure(val code: String, message: String) : Exception(message)
internal data class EncodedFormat(val rate: Int, val channels: Int, val samples: Int, val aacIndex: Int = -1)
internal data class EncodedPacket(val bytes: ByteArray, val format: EncodedFormat, val timeUs: Long? = null)

