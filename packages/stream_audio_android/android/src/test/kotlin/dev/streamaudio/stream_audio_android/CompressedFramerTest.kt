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
