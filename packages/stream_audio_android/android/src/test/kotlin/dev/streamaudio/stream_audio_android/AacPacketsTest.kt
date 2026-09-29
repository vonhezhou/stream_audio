package dev.streamaudio.stream_audio_android
import org.junit.Test
import org.junit.Assert.*

class AacPacketsTest {
    @Test fun canonicalAscAndUnsupportedFlags() {
        assertEquals(EncodedFormat(24000, 1, 1024, 6), AacConfig.parse(byteArrayOf(0x13, 0x08)))
        assertEquals(EncodedFormat(48000, 2, 1024, 3), AacConfig.parse(byteArrayOf(0x11, 0x90.toByte())))
        for (bits in listOf(0x2b08, 0x130c, 0x1788, 0x1300, 0x1318, 0x1608)) {
            try { AacConfig.parse(byteArrayOf((bits shr 8).toByte(), bits.toByte())); fail("Accepted $bits") }
            catch (e: StreamFailure) { assertEquals("unsupportedFormat", e.code) }
        }
        try { AacConfig.parse(byteArrayOf(0x13)); fail("Truncated ASC") }
        catch (e: StreamFailure) { assertEquals("invalidInput", e.code) }
    }
    @Test fun queuePreservesBoundariesAndReleasesCapacity() {
        val q = AacPacketQueue()
        assertTrue(q.offer(byteArrayOf(1, 2), 3)); assertFalse(q.offer(byteArrayOf(3, 4), 3))
        assertTrue(q.offer(byteArrayOf(3), 3)); assertEquals(3, q.bytes)
        assertArrayEquals(byteArrayOf(1, 2), q.poll()); assertArrayEquals(byteArrayOf(3), q.poll())
        repeat(3) {
            repeat(1024) { assertTrue(q.offer(byteArrayOf(it.toByte()), 2048)) }
            assertFalse(q.offer(byteArrayOf(0), 2048))
            repeat(1024) { assertArrayEquals(byteArrayOf(it.toByte()), q.poll()) }
        }
        q.offer(byteArrayOf(1), 3); q.clear(); assertEquals(0, q.bytes); assertNull(q.poll())
    }
}
