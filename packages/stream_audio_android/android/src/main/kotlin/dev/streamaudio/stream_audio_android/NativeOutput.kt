package dev.streamaudio.stream_audio_android
import io.flutter.plugin.common.MethodChannel

internal interface NativeOutput {
    fun open(result: MethodChannel.Result)
    fun call(method: String, bytes: ByteArray?, incoming: MethodChannel.Result)
    fun dispose(done: (() -> Unit)? = null)
}
