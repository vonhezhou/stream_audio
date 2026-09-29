package dev.streamaudio.stream_audio_android
import io.flutter.plugin.common.MethodChannel

internal interface NativeOutput {
    fun open(result: MethodChannel.Result)
    fun call(method: String, bytes: ByteArray?, incoming: MethodChannel.Result)
    fun writePackets(packets: List<ByteArray>?, result: MethodChannel.Result) {
        result.error("invalidInput", "This stream accepts byte writes", null)
    }
    fun dispose(done: (() -> Unit)? = null)
}
