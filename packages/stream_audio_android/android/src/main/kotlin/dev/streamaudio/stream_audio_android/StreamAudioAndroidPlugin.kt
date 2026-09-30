package dev.streamaudio.stream_audio_android

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Per-engine handles with generation-scoped PCM output. */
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
        if (call.method == "capabilities") {
            if ((args["protocol"] as? Number)?.toInt() != 1 || messenger == null) {
                result.error("protocol", "Unsupported protocol or detached engine", null); return
            }
            try { result.success(NativeAudioCapabilities.message()) }
            catch (error: Exception) { result.error("nativeFailure", "Codec enumeration failed: ${error.message}", null) }
            return
        }
        if (call.method == "create") {
            val currentMessenger = messenger
            if ((args["protocol"] as? Number)?.toInt() != 1 || currentMessenger == null) {
                result.error("protocol", "Unsupported protocol or detached engine", null)
                return
            }
            val id = nextId++
            val owner = if (args["nativeData"] == true) NativeData.create() else 0L
            if (args["nativeData"] == true && owner == 0L) {
                result.error("nativeFailure", "Native data owner allocation failed", null); return
            }
            players[id] = PlayerEvents(id, currentMessenger, owner)
            result.success(if (owner > 0) mapOf("playerId" to id, "dataOwner" to owner) else id)
            return
        }
        val id = (args["playerId"] as? Number)?.toLong()
        if (id == null) {
            result.error("invalidInput", "Missing playerId", null)
            return
        }
        if (call.method == "dispose") {
            val player = players.remove(id)
            if (player == null) result.success(null) else player.close { result.success(null) }
            return
        }
        if (players[id] == null) {
            result.error("disposed", "Unknown or disposed player", null)
            return
        }
        val player = players[id]!!
        val generation = (args["generation"] as? Number)?.toLong() ?: 0
        if (generation < 1) { result.error("invalidInput", "Missing generation", null); return }
        if (call.method == "open") {
            val config = args["config"] as? Map<*, *>
            val compressed = (config?.get("input") as? Map<*, *>)?.get("kind") in listOf("mp3", "adts", "aacPackets", "opusPackets", "oggOpus")
            val invalid = if (config == null) "invalidInput" else if (compressed) CompressedOutput.validate(config) else PcmOutput.validate(config)
            if (config == null || invalid != null) {
                result.error(invalid ?: "invalidInput", "Unsupported or invalid stream config", null); return
            }
            player.output?.dispose()
            player.generation = generation
            val output: NativeOutput = if (compressed) CompressedOutput(generation, config) { data -> player.emit(data) } else PcmOutput(generation, config) { data -> player.emit(data) }
            player.output = output
            output.open(result)
        } else if (call.method == "stop") {
            if (generation != player.generation) { result.success(null); return }
            val output = player.output; player.output = null
            if (output == null) result.success(null) else output.dispose { result.success(null) }
        } else {
            if (generation != player.generation || player.output == null) {
                result.error("inputClosed", "No matching stream", null); return
            }
            if (call.method == "writeNative") {
                val token = (args["token"] as? Number)?.toLong() ?: 0L
                val raw = args["lengths"]
                if (raw != null && (raw !is List<*> || raw.size !in 1..1024 || raw.any { it !is Int || it <= 0 || it > 1048576 })) {
                    result.error("invalidInput", "Invalid packet lengths", null); return
                }
                val lengths = (raw as? List<*>)?.map { it as Int }?.toIntArray()
                val payload = NativeData.take(player.dataOwner, token, lengths)
                if (payload == null) { result.error("invalidInput", "Missing or invalid native payload", null); return }
                if (lengths == null) player.output!!.call("write", payload[0], result)
                else player.output!!.writePackets(payload.toList(), result)
            } else if (call.method == "writePackets") {
                val raw = args["packets"] as? List<*>
                val packets = if (raw != null && raw.all { it is ByteArray }) raw.map { it as ByteArray } else null
                player.output!!.writePackets(packets, result)
            } else player.output!!.call(call.method, args["bytes"] as? ByteArray, result)
        }
    }

    private class PlayerEvents(id: Long, messenger: BinaryMessenger, val dataOwner: Long) : EventChannel.StreamHandler {
        var output: NativeOutput? = null
        var generation = 0L
        fun emit(data: Map<String, Any>) {
            if (data["generation"] == generation) sink?.success(data + ("playerId" to playerId))
        }
        private val playerId = id
        private val channel = EventChannel(messenger, "dev.streamaudio/events/$id")
        private var sink: EventChannel.EventSink? = null
        init { channel.setStreamHandler(this) }
        override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
            sink = events
            events.success(mapOf("type" to "ready", "playerId" to playerId))
        }
        override fun onCancel(arguments: Any?) { sink = null }
        fun close(done: (() -> Unit)? = null) {
            if (dataOwner > 0) NativeData.destroy(dataOwner)
            val old = output; output = null
            if (old == null) done?.invoke() else old.dispose(done)
            sink = null
            channel.setStreamHandler(null)
        }
    }
}
