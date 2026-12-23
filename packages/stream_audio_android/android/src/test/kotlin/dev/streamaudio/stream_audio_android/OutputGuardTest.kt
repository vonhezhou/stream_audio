package dev.streamaudio.stream_audio_android
import org.junit.Test
import org.junit.Assert.*

class OutputGuardTest {
    @Test fun pauseAndUnderflowDoNotTimeOutAndProgressRenewsDeadline() {
        val guard = OutputGuard()
        assertFalse(guard.stalled(0, 0, false, false))
        assertFalse(guard.stalled(60000, 0, false, false))
        assertFalse(guard.stalled(60001, 0, true, true))
        assertFalse(guard.stalled(120000, 0, true, true))
        assertFalse(guard.stalled(120001, 0, true, false))
        assertFalse(guard.stalled(129000, 1, true, false))
        assertFalse(guard.stalled(138999, 1, true, false))
        assertTrue(guard.stalled(139000, 1, true, false))
    }
    @Test fun pcmAcknowledgementRestartsDeadlineAfterLongBackpressure() {
        val guard = OutputGuard()
        assertFalse(guard.stalled(0, 1, true, false))
        // PCM 暂停期间解码线程不再轮询。恢复后若一直没有新输出，仍应报超时。
        guard.reset()
        assertFalse(guard.stalled(30000, 1, true, false))
        assertTrue(guard.stalled(40000, 1, true, false))
    }

    @Test fun blockedWriteBeforeEofExcludesIdleAndPause() {
        val guard = OutputGuard()
        assertFalse(guard.stalled(0, 0, false, false))
        assertFalse(guard.stalled(30000, 0, false, false, blocked = true))
        assertFalse(guard.stalled(39000, 0, false, true, blocked = true))
        assertFalse(guard.stalled(60000, 0, false, false, blocked = true))
        assertFalse(guard.stalled(69999, 1, false, false, blocked = true))
        assertFalse(guard.stalled(79998, 1, false, false, blocked = true))
        assertTrue(guard.stalled(79999, 1, false, false, blocked = true))
    }

    @Test fun zeroIsAValidMonotonicOrigin() {
        val guard = OutputGuard()
        assertFalse(guard.stalled(0, 0, true, false))
        assertFalse(guard.stalled(9999, 0, true, false))
        assertTrue(guard.stalled(10000, 0, true, false))
    }
}
