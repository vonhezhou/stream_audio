package dev.streamaudio.stream_audio_android

import java.io.File
import org.junit.Test
import org.junit.Assert.*

class Media3StreamParserTest {
    private fun fixture(ext: String): ByteArray {
        val root = generateSequence(File(System.getProperty("user.dir")!!).absoluteFile) { it.parentFile }
            .first { File(it, "example/assets/audio/tone.$ext").exists() }
        return File(root, "example/assets/audio/tone.$ext").readBytes()
    }
    private fun packets(data: ByteArray, kind: String, chunk: Int, capacity: Int = 8192): List<List<Byte>> {
        val parser = Media3StreamParser(kind, capacity)
        val result = mutableListOf<List<Byte>>()
        var offset = 0
        val deadline = System.nanoTime() + 5_000_000_000L
        try {
            while (System.nanoTime() < deadline) {
                if (offset < data.size) {
                    val block = data.copyOfRange(offset, minOf(data.size, offset + chunk))
                    val accepted = parser.append(block, 0)
                    block.fill(0x55) // parser owns accepted bytes
                    offset += accepted
                }
                val packet = parser.next(offset == data.size)
                if (packet != null) result.add(packet.bytes.toList())
                if (parser.finished) return result
                Thread.sleep(0, 100000)
            }
            fail("Parser stalled"); return result
        } finally { parser.clear(); parser.clear() }
    }
    @Test fun packetsAndOwnershipAreIndependentOfChunkBoundaries() {
        for ((kind, ext) in listOf("mp3" to "mp3", "adts" to "aac")) {
            val data = fixture(ext)
            val baseline = packets(data, kind, data.size)
            assertEquals(if (kind == "mp3") 15 else 9, baseline.size)
            for (capacity in listOf(127, 8192)) for (chunk in listOf(1, 7, 17, 511, 8192))
                assertEquals(baseline, packets(data, kind, chunk, capacity))
        }
    }
    @Test fun emptyInvalidAndTruncatedInputFollowLibrarySemantics() {
        for ((kind, ext) in listOf("mp3" to "mp3", "adts" to "aac")) {
            assertTrue(packets(ByteArray(0), kind, 1).isEmpty())
            try { packets(ByteArray(12), kind, 1); fail("Invalid input accepted") }
            catch (e: StreamFailure) { assertEquals("malformedInput", e.code) }
            val data = fixture(ext)
            val baseline = packets(data, kind, 511)
            assertEquals(baseline.dropLast(1), packets(data.copyOf(data.size - 1), kind, 1))
        }
    }
    @Test fun id3BudgetAppliesBeforeLargeAllocation() {
        val tag = ByteArray(20010)
        "ID3".toByteArray().copyInto(tag); tag[3] = 3
        tag[7] = 1; tag[8] = 28; tag[9] = 32
        val audio = fixture("mp3")
        assertEquals(packets(audio, "mp3", 8192), packets(tag + audio, "mp3", 511))
        val large = tag.copyOf(10)
        large[6] = 127; large[7] = 127; large[8] = 127; large[9] = 127
        try { packets(large, "mp3", 1); fail("Oversized ID3 accepted") }
        catch (e: StreamFailure) { assertEquals("inputTooLarge", e.code) }
    }
    @Test fun cancellationWakesInputAndOutputWaits() {
        val data = fixture("mp3")
        for (i in 0 until 30) {
            val parser = Media3StreamParser("mp3", 8192)
            if (i % 2 == 1) parser.append(data, 0)
            parser.next(false)
            Thread.sleep(2)
            assertFalse(parser.finished)
            parser.clear()
        }
    }
}
