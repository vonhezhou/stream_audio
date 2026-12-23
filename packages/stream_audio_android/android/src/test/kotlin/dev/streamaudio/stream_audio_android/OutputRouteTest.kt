package dev.streamaudio.stream_audio_android

import org.junit.Assert.*
import org.junit.Test

class OutputRouteTest {
    @Test fun lateSelectionAfterEmptyCallbackStillDetectsNextDeviceChange() {
        val route = OutputRoute(24000)
        route.onPlay(0)
        assertFalse(route.changed(null, false))
        assertFalse(route.changed(null, true))
        assertTrue(route.needsCheck(240))
        assertFalse(route.changed(null, false))
        assertFalse(route.needsCheck(2639))
        assertTrue(route.needsCheck(2640))
        assertFalse(route.changed(7, false))
        assertFalse(route.needsCheck(24000))
        assertTrue(route.changed(8, true))
    }

    @Test fun missingDeviceStopsPollingUntilResumeEvenAcrossHeadWrap() {
        val route = OutputRoute(48000)
        val start = (1L shl 32) - 1
        route.onPlay(start)
        assertFalse(route.needsCheck(start))
        for (offset in listOf(1, 4801, 14401, 33601)) {
            assertTrue(route.needsCheck(start + offset))
            assertFalse(route.changed(null, false))
            assertFalse(route.needsCheck(start + offset))
        }
        assertFalse(route.needsCheck(start + 480000))
        route.onPlay(start + 480000)
        assertTrue(route.needsCheck(start + 480001))
    }

    @Test fun resumeWithoutDeviceRetainsBaselineAndDistinguishesLossNotification() {
        val route = OutputRoute(24000)
        route.onPlay(0)
        assertFalse(route.changed(3, false))
        assertFalse(route.needsCheck(2400))
        route.onPlay(2400)
        assertFalse(route.changed(null, false))
        assertTrue(route.needsCheck(2401))
        assertTrue(route.changed(4, false))
        assertTrue(route.changed(null, true))
    }

    @Test fun resumeWithStaleIdChecksAgainAfterPlaybackAdvances() {
        val route = OutputRoute(48000)
        route.onPlay(0)
        assertFalse(route.changed(7, false))
        route.onPlay(12000)
        assertFalse(route.changed(7, false))
        assertFalse(route.changed(7, true))
        assertFalse(route.needsCheck(12000))
        assertTrue(route.needsCheck(12001))
        assertTrue(route.changed(8, false))
    }

    @Test fun stableResumeStopsAfterFirstProgressCheck() {
        val route = OutputRoute(48000)
        route.onPlay(0)
        assertFalse(route.changed(7, false))
        route.onPlay(12000)
        assertFalse(route.changed(7, false))
        assertTrue(route.needsCheck(12001))
        assertFalse(route.changed(7, false))
        assertFalse(route.needsCheck(60000))
    }

    @Test fun segmentCompletionRechecksEstablishedDeviceWithoutRestartingPolling() {
        val route = OutputRoute(48000)
        val start = (1L shl 32) - 100
        route.onPlay(start)
        assertFalse(route.changed(7, false))
        assertFalse(route.needsCheck(start + 100))
        assertTrue(route.needsCheck(start + 576, completing = true))
        assertFalse(route.changed(null, false))
        assertFalse(route.needsCheck(start + 577))
        assertTrue(route.needsCheck(start + 1152, completing = true))
        assertTrue(route.changed(8, false))
    }

    @Test fun shortSegmentsDoNotSpendMissingRouteRetriesEarly() {
        val route = OutputRoute(24000)
        route.onPlay(0)
        assertTrue(route.needsCheck(1, completing = true))
        assertFalse(route.changed(null, false))
        for (head in 2L..2400L) assertFalse(route.needsCheck(head, completing = true))
        assertTrue(route.needsCheck(2401, completing = true))
        assertFalse(route.changed(7, false))
        assertFalse(route.needsCheck(2402))
    }
}
