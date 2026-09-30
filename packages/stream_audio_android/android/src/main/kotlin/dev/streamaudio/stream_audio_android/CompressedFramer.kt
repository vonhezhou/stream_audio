package dev.streamaudio.stream_audio_android

internal class StreamFailure(val code: String, message: String) : Exception(message)
internal data class EncodedFormat(val rate: Int, val channels: Int, val samples: Int, val aacIndex: Int = -1)
internal data class EncodedPacket(val bytes: ByteArray, val format: EncodedFormat)

/** Strict frame boundaries; never resynchronizes past unknown or corrupt bytes. */
internal class CompressedFramer(private val kind: String, val capacity: Int) {
    private var ring = ByteArray(capacity)
    var size = 0; private set
    private var head = 0
    private var skip = 0
    private var leading = true
    private var trailer = false
    var format: EncodedFormat? = null; private set
    fun append(bytes: ByteArray, offset: Int, limit: Int = Int.MAX_VALUE): Int {
        val count = minOf(bytes.size - offset, capacity - size, limit.coerceAtLeast(0))
        if (count == 0) return 0
        val tail = (head + size) % capacity
        if (count == 1) {
            ring[tail] = bytes[offset]
            size++
            return 1
        }
        val first = minOf(count, capacity - tail)
        // Retain owned storage while copying each contiguous side of the ring.
        bytes.copyInto(ring, tail, offset, offset + first)
        if (first < count) bytes.copyInto(ring, 0, offset + first, offset + count)
        size += count; return count
    }
    fun clear() { ring = ByteArray(0); size = 0; skip = 0 }
    private fun b(i: Int) = ring[(head + i) % capacity].toInt() and 255
    private fun drop(n: Int) { head = (head + n) % capacity; size -= n }
    private fun bad(message: String): Nothing = throw StreamFailure("malformedInput", message)
    private fun unsupported(message: String): Nothing = throw StreamFailure("unsupportedFormat", message)
    private fun need(n: Int, eof: Boolean): Boolean {
        if (size >= n) return true
        if (eof && size > 0) throw StreamFailure("truncatedInput", "Incomplete encoded frame/header")
        return false
    }
    fun next(eof: Boolean): EncodedPacket? {
        while (true) {
            if (skip > 0) {
                val n = minOf(size, skip); drop(n); skip -= n
                if (skip > 0) { if (eof) throw StreamFailure("truncatedInput", "Incomplete metadata"); return null }
            }
            if (size == 0) return null
            if (trailer) bad("Bytes after ID3v1 trailer")
            if (!need(3, eof)) return null
            if (kind == "mp3" && leading && b(0) == 73 && b(1) == 68 && b(2) == 51) {
                if (!need(10, eof)) return null
                val version = b(3); val flags = b(5)
                if (version !in 2..4 || b(4) == 255) unsupported("Unsupported ID3 version")
                if ((6..9).any { b(it) >= 128 }) bad("Invalid ID3 synchsafe size")
                val length = (b(6) shl 21) or (b(7) shl 14) or (b(8) shl 7) or b(9)
                if (length > 16 * 1024 * 1024) unsupported("ID3 tag exceeds 16 MiB")
                skip = 10 + length + if (version == 4 && flags and 16 != 0) 10 else 0
                continue
            }
            if (kind == "mp3" && !leading && b(0) == 84 && b(1) == 65 && b(2) == 71) {
                skip = 128; trailer = true; continue
            }
            val f: EncodedFormat
            val length: Int
            var header = 0
            if (kind == "adts") {
                if (!need(7, eof)) return null
                if (b(0) != 255 || b(1) and 0xf6 != 0xf0) bad("Invalid ADTS sync/layer")
                val index = (b(2) shr 2) and 15
                val channels = ((b(2) and 1) shl 2) or (b(3) shr 6)
                if (b(2) shr 6 != 1 || index > 12 || channels !in 1..2 || b(6) and 3 != 0)
                    unsupported("Requires AAC-LC, explicit mono/stereo, one raw block")
                val rates = intArrayOf(96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000,7350)
                if (rates[index] < 8000) unsupported("Sample rate below output minimum")
                header = if (b(1) and 1 == 1) 7 else 9
                length = ((b(3) and 3) shl 11) or (b(4) shl 3) or (b(5) shr 5)
                if (length <= header) bad("Empty ADTS frame")
                f = EncodedFormat(rates[index], channels, 1024, index)
            } else {
                if (!need(4, eof)) return null
                if (b(0) != 255 || b(1) and 0xe0 != 0xe0) bad("Invalid MP3 sync")
                val version = (b(1) shr 3) and 3
                if (version == 1 || (b(1) shr 1) and 3 != 1) unsupported("Requires MPEG Layer III")
                val bitrate = b(2) shr 4; val index = (b(2) shr 2) and 3
                if (bitrate == 0) unsupported("Free-format MP3 is unsupported")
                if (bitrate == 15 || index == 3 || b(3) and 3 == 2) bad("Reserved MP3 header")
                val rates = intArrayOf(44100,48000,32000)
                val rate = rates[index] / if (version == 3) 1 else if (version == 2) 2 else 4
                val table = if (version == 3) intArrayOf(0,32,40,48,56,64,80,96,112,128,160,192,224,256,320) else intArrayOf(0,8,16,24,32,40,48,56,64,80,96,112,128,144,160)
                length = (if (version == 3) 144000 else 72000) * table[bitrate] / rate + ((b(2) shr 1) and 1)
                f = EncodedFormat(rate, if (b(3) shr 6 == 3) 1 else 2, if (version == 3) 1152 else 576)
            }
            if (!need(length, eof)) return null
            if (format != null && format != f) unsupported("Stream format changed")
            format = f; leading = false
            val packet = ByteArray(length - header)
            val start = (head + header) % capacity
            val first = minOf(packet.size, capacity - start)
            ring.copyInto(packet, 0, start, start + first)
            if (first < packet.size) ring.copyInto(packet, first, 0, packet.size - first)
            drop(length)
            return EncodedPacket(packet, f)
        }
    }
}
