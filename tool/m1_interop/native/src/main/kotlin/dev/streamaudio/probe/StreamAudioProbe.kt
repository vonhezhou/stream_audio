package dev.streamaudio.probe

class StreamAudioProbe {
    fun checksum(bytes: ByteArray): Long = bytes.sumOf { (it.toInt() and 255).toLong() }
    fun optionalLabel(label: String?): String? = label
}
