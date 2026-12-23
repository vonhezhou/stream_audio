package dev.streamaudio.stream_audio_android

import org.junit.Assert.*
import org.junit.Test

class FreezeCursorTest {
    @Test fun lateMixerProgressRestartsObservation() {
        val cursor = FreezeCursor(500, 265056)
        assertFalse(cursor.ready(520, 265056, 384000))
        assertFalse(cursor.ready(522, 266112, 384000))
        assertFalse(cursor.ready(551, 266112, 384000))
        assertTrue(cursor.ready(552, 266112, 384000))
    }

    @Test fun repeatedPumpCallsDoNotShortenObservation() {
        val cursor = FreezeCursor(100, 960)
        repeat(20) { assertFalse(cursor.ready(101, 960, 48000)) }
        assertFalse(cursor.ready(129, 960, 48000))
        assertTrue(cursor.ready(130, 960, 48000))
    }

    @Test fun drainAndContinuedMovementHaveFiniteWaits() {
        assertTrue(FreezeCursor(0, 900).ready(1, 960, 960))
        val cursor = FreezeCursor(0, 0)
        for (i in 1L..9L) assertFalse(cursor.ready(i * 10, i * 480, 48000))
        assertTrue(cursor.ready(100, 4800, 48000))
    }
}
