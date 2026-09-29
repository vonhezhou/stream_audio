package dev.streamaudio.stream_audio_android

internal object AacConfig {
    fun parse(asc: ByteArray?): EncodedFormat {
        if (asc == null || asc.size < 2) throw StreamFailure("invalidInput", "Missing or truncated ASC")
        if (asc.size != 2) throw StreamFailure("unsupportedFormat", "Requires canonical two-byte AAC-LC ASC")
        val bits = ((asc[0].toInt() and 255) shl 8) or (asc[1].toInt() and 255)
        val objectType = bits shr 11
        val index = (bits shr 7) and 15
        val channels = (bits shr 3) and 15
        if (objectType != 2 || index > 11 || channels !in 1..2 || bits and 7 != 0)
            throw StreamFailure("unsupportedFormat", "Requires AAC-LC, indexed 8-96 kHz, mono/stereo, 1024 samples, no extensions")
        val rates = intArrayOf(96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000)
        return EncodedFormat(rates[index], channels, 1024, index)
    }
}

/** Complete access units only. Byte capacity and object count are independently bounded. */
internal class AacPacketQueue {
    private val packets = java.util.ArrayDeque<ByteArray>()
    var bytes = 0; private set
    fun offer(packet: ByteArray, budget: Int): Boolean {
        if (packets.size >= 1024 || bytes + packet.size > budget) return false
        packets.addLast(packet); bytes += packet.size; return true
    }
    fun poll(): ByteArray? = packets.pollFirst()?.also { bytes -= it.size }
    fun clear() { packets.clear(); bytes = 0 }
}
