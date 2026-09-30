package dev.streamaudio.stream_audio_android
import java.io.File
import org.junit.Test
import org.junit.Assert.*

class CompressedFramerTest {
    private fun fixture(ext: String): ByteArray {
        val root = generateSequence(File(System.getProperty("user.dir")!!).absoluteFile) { it.parentFile }
            .first { File(it, "example/assets/audio/tone.$ext").exists() }
        return File(root, "example/assets/audio/tone.$ext").readBytes()
    }
    private fun packets(data: ByteArray, kind: String, chunk: Int): List<List<Byte>> {
        val parser = CompressedFramer(kind, 8192)
        val output = mutableListOf<List<Byte>>()
        var offset = 0
        while (offset < data.size) {
            val block = data.copyOfRange(offset, minOf(data.size, offset + chunk))
            var used = 0
            while (used < block.size) {
                used += parser.append(block, used)
                while (true) { val packet = parser.next(false) ?: break; output.add(packet.bytes.toList()) }
            }
            offset += block.size
        }
        while (true) { val packet = parser.next(true) ?: break; output.add(packet.bytes.toList()) }
        return output
    }
    @Test fun mp3AndAdtsPacketsAreIndependentOfChunkBoundaries() {
        for ((kind, ext) in listOf("mp3" to "mp3", "adts" to "aac")) {
            val data = fixture(ext); val baseline = packets(data, kind, data.size)
            assertTrue(baseline.isNotEmpty())
            for (chunk in listOf(1, 2, 7, 17, 511, 8192)) assertEquals(baseline, packets(data, kind, chunk))
        }
    }
    @Test fun truncationAndInvalidSyncNeverSilentlyResynchronize() {
        for ((kind, ext) in listOf("mp3" to "mp3", "adts" to "aac")) {
            val data = fixture(ext)
            try { packets(data.copyOf(data.size - 1), kind, 1); fail("Truncation accepted") }
            catch (e: StreamFailure) { assertEquals("truncatedInput", e.code) }
            try { packets(ByteArray(12), kind, 1); fail("Bad sync accepted") }
            catch (e: StreamFailure) { assertEquals("malformedInput", e.code) }
        }
    }
    @Test fun oversizedId3IsSkippedIncrementallyWithinInputCapacity() {
        val tag = ByteArray(10 + 20000)
        "ID3".toByteArray().copyInto(tag); tag[3] = 3
        tag[7] = 1; tag[8] = 28; tag[9] = 32 // synchsafe 20,000
        val audio = fixture("mp3")
        assertEquals(packets(audio, "mp3", 8192), packets(tag + audio, "mp3", 17))
    }
    @Test fun ringWrapAndOwnedPacketsSurviveOverwriteAndClear() {
        for (capacity in 31..67) for (crc in listOf(false, true)) {
            val source = java.io.ByteArrayOutputStream()
            source.write(byteArrayOf(99, 98, 97))
            val expected = (0 until 200).map { i ->
                val payload = ByteArray(1 + i % 21) { (it * 17 + i).toByte() }
                val length = payload.size + if (crc) 9 else 7
                source.write(byteArrayOf(255.toByte(), (if (crc) 240 else 241).toByte(), 88, 64,
                    (length shr 3).toByte(), ((length and 7) shl 5 or 31).toByte(), 252.toByte()))
                if (crc) source.write(byteArrayOf(0, 0))
                source.write(payload)
                payload.toList()
            }
            val input = source.toByteArray()
            val parser = CompressedFramer("adts", capacity)
            val actual = mutableListOf<List<Byte>>()
            val retained = mutableListOf<ByteArray>()
            var offset = 3
            var step = 0
            while (offset < input.size) {
                assertEquals(0, parser.append(input, offset, 0))
                assertEquals(0, parser.append(input, offset, -1))
                val n = parser.append(input, offset, 1 + step++ % 47)
                assertTrue(n > 0)
                offset += n
                assertTrue(parser.size <= capacity)
                while (true) { val packet = parser.next(false) ?: break; retained.add(packet.bytes) }
            }
            assertNull(parser.next(true))
            assertEquals(0, parser.size)
            parser.clear()
            retained.forEach { actual.add(it.toList()) }
            assertEquals(expected, actual)
        }
        val parser = CompressedFramer("adts", 31)
        val input = byteArrayOf(99, 255.toByte(), 241.toByte(), 88, 64, 1, 31, 252.toByte(), 42)
        assertEquals(8, parser.append(input, 1))
        input[8] = 0
        val packet = parser.next(true)!!
        parser.clear()
        assertArrayEquals(byteArrayOf(42), packet.bytes)
    }

    @Test fun midstreamFormatChangesAreRejected() {
        val mp3 = packets(fixture("mp3"), "mp3", 8192).first().toByteArray()
        val changedMp3 = mp3.copyOf(); changedMp3[3] = (changedMp3[3].toInt() and 63).toByte()
        val adts = fixture("aac")
        val length = ((adts[3].toInt() and 3) shl 11) or ((adts[4].toInt() and 255) shl 3) or ((adts[5].toInt() and 255) shr 5)
        val firstAdts = adts.copyOf(length)
        val changedAdts = firstAdts.copyOf(); changedAdts[2] = (changedAdts[2].toInt() xor 4).toByte()
        for ((kind, data) in listOf("mp3" to (mp3 + changedMp3), "adts" to (firstAdts + changedAdts))) {
            try { packets(data, kind, 1); fail("Format change accepted") }
            catch (e: StreamFailure) { assertEquals("unsupportedFormat", e.code) }
        }
    }

}
