package dev.streamaudio.stream_audio_android

import android.os.Handler
import android.os.Looper
import android.os.Message
import io.flutter.plugin.common.MethodChannel

internal interface NativeOutput {
    fun open(result: MethodChannel.Result)
    fun call(method: String, bytes: ByteArray?, incoming: MethodChannel.Result)
    fun writePackets(packets: List<ByteArray>?, result: MethodChannel.Result) {
        result.error("invalidInput", "This stream accepts byte writes", null)
    }
    fun dispose(done: (() -> Unit)? = null)
}

/** 音频回调仍在主线程执行。统一使用异步消息，避免首帧前的绘制屏障逐块延迟交付和确认。 */
internal class AudioCallbacks {
    private val handler = Handler(Looper.getMainLooper())

    fun post(callback: Runnable) {
        val message = Message.obtain(handler, callback)
        message.isAsynchronous = true
        message.sendToTarget()
    }
}
