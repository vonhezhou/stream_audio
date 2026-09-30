package dev.streamaudio.stream_audio_android

import org.junit.Assert.*
import org.junit.Test

class AudioCapabilitiesTest {
    @Test fun bundledOpusRoutesAreIndependentOfSystemDecoder() {
        val value = NativeAudioCapabilities.describe(setOf("audio/mpeg", "audio/mp4a-latm", "audio/opus"), "test")
        assertEquals(listOf("mp3", "aac", "opus"), value["systemDecoders"])
        assertEquals(listOf("pcm", "opusPackets", "oggOpus", "mp3", "adts", "aacPackets"), value["inputs"])
    }
    @Test fun absentDecoderRemovesOnlyItsRoutes() {
        val value = NativeAudioCapabilities.describe(setOf("AUDIO/MP4A-LATM", "audio/unknown"), "test")
        assertEquals(listOf("aac"), value["systemDecoders"])
        assertEquals(listOf("pcm", "opusPackets", "oggOpus", "adts", "aacPackets"), value["inputs"])
        assertEquals(listOf("pcm", "opusPackets", "oggOpus"), NativeAudioCapabilities.describe(emptySet(), "test")["inputs"])
    }
}
