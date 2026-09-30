package dev.streamaudio.stream_audio_android

import android.media.MediaCodecList
import android.os.Build

internal object NativeAudioCapabilities {
    // REGULAR_CODECS excludes codecs requiring special/secure input modes.
    fun message(): Map<String, Any> {
        val types = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
            .filter { !it.isEncoder }.flatMap { it.supportedTypes.toList() }.toSet()
        return describe(types, "${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
    }

    internal fun describe(types: Set<String>, osVersion: String): Map<String, Any> {
        val decoders = listOf("audio/mpeg" to "mp3", "audio/mp4a-latm" to "aac", "audio/opus" to "opus")
            .filter { (mime, _) -> types.any { it.equals(mime, ignoreCase = true) } }.map { it.second }
        val inputs = mutableListOf("pcm", "opusPackets", "oggOpus")
        if ("mp3" in decoders) inputs.add("mp3")
        if ("aac" in decoders) inputs.addAll(listOf("adts", "aacPackets"))
        return mapOf("version" to 1, "platform" to "android", "osVersion" to osVersion,
            "inputs" to inputs, "systemDecoders" to decoders, "softwareDecoders" to listOf("opus"))
    }
}
