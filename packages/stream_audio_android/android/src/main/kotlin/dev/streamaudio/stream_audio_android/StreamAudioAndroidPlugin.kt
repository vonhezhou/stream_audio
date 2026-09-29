package dev.streamaudio.stream_audio_android

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Per-engine handles and event readiness; playback is deliberately unavailable in M1. */
class StreamAudioAndroidPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var messenger: BinaryMessenger? = null
    private var control: MethodChannel? = null
    private var nextId = 1L
    private val players = mutableMapOf<Long, PlayerEvents>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        messenger = binding.binaryMessenger
        control = MethodChannel(binding.binaryMessenger, "dev.streamaudio/control").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        control?.setMethodCallHandler(null)
        control = null
        players.values.forEach { it.close() }
        players.clear()
        messenger = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        if (call.method == "create") {
            val currentMessenger = messenger
            if ((args["protocol"] as? Number)?.toInt() != 1 || currentMessenger == null) {
                result.error("protocol", "Unsupported protocol or detached engine", null)
                return
            }
            val id = nextId++
            players[id] = PlayerEvents(id, currentMessenger)
            result.success(id)
            return
        }
        val id = (args["playerId"] as? Number)?.toLong()
        if (id == null) {
            result.error("invalidInput", "Missing playerId", null)
            return
        }
        if (call.method == "dispose") {
            players.remove(id)?.close()
            result.success(null)
            return
        }
        if (players[id] == null) {
            result.error("disposed", "Unknown or disposed player", null)
            return
        }
        when (call.method) {
            "open" -> result.error("unsupportedFormat", "M1 provides lifecycle only; PCM arrives in M2", null)
            "stop" -> result.success(null)
            "write", "writePackets", "pause", "resume", "endInput" ->
                result.error("inputClosed", "No active stream", null)
            else -> result.notImplemented()
        }
    }

    private class PlayerEvents(id: Long, messenger: BinaryMessenger) : EventChannel.StreamHandler {
        private val playerId = id
        private val channel = EventChannel(messenger, "dev.streamaudio/events/$id")
        private var sink: EventChannel.EventSink? = null
        init { channel.setStreamHandler(this) }
        override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
            sink = events
            events.success(mapOf("type" to "ready", "playerId" to playerId))
        }
        override fun onCancel(arguments: Any?) { sink = null }
        fun close() {
            sink = null
            channel.setStreamHandler(null)
        }
    }
}
