package dev.streamaudio.stream_audio_android

import android.os.Build
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec

/** Per-engine handles with generation-scoped PCM output. */
class StreamAudioAndroidPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var messenger: BinaryMessenger? = null
    private var control: MethodChannel? = null
    private var nextId = 1L
    private val players = mutableMapOf<Long, PlayerEvents>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        messenger = binding.binaryMessenger
        // API 24–27 的 Flutter 平台队列会等待绘制屏障。仅让串行后台队列
        // 接收并解包控制消息，播放器、恢复窗口和事件通道仍只在主线程访问。
        val queue = if (Build.VERSION.SDK_INT < 28) binding.binaryMessenger.makeBackgroundTaskQueue() else null
        val channel = MethodChannel(binding.binaryMessenger, "dev.streamaudio/control", StandardMethodCodec.INSTANCE, queue)
        control = channel
        if (queue == null) {
            channel.setMethodCallHandler(this)
        } else {
            val main = AudioCallbacks()
            channel.setMethodCallHandler { call, result ->
                main.post {
                    if (control !== channel) {
                        result.error("disposed", "Engine detached", null)
                        return@post
                    }
                    // 异步转发后已离开 MethodChannel 的异常捕获范围。
                    try {
                        onMethodCall(call, result)
                    } catch (e: RuntimeException) {
                        result.error("error", e.message, null)
                    }
                }
            }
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
            val decoder = args["reuseDecoderEvents"] == true
            val slot = if (decoder || args["reusePlayerEvents"] == true) {
                val used = players.values.filter { it.decoder == decoder }.mapNotNull { it.slot }.toSet()
                (0..used.size).first { it !in used }
            } else null
            players[id] = PlayerEvents(id, currentMessenger, owner, slot, decoder)
            if (slot != null) {
                val response = mutableMapOf<String, Any>("playerId" to id, (if (decoder) "decoderSlot" else "playerSlot") to slot)
                if (owner > 0) response["dataOwner"] = owner
                result.success(response)
                return
            }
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
            if (call.method == "writeDecoded") {
                val source = (args["source"] as? Number)?.toLong()
                val offset = (args["offset"] as? Number)?.toLong() ?: -1L
                val length = (args["length"] as? Number)?.toInt() ?: 0
                val data = (players[source]?.output as? CompressedOutput)?.readDecoded(offset, length)
                if (data == null || player.output !is PcmOutput) {
                    result.error("invalidInput", "Invalid decoder window", null); return
                }
                player.output!!.call("writeDecoded", data, result)
            } else if (call.method == "writeNative") {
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

    private class PlayerEvents(id: Long, messenger: BinaryMessenger, val dataOwner: Long, val slot: Int?, val decoder: Boolean) : EventChannel.StreamHandler {
        var output: NativeOutput? = null
        var generation = 0L
        fun emit(data: Map<String, Any>) {
            if (data["generation"] == generation) sink?.success(data + ("playerId" to playerId))
        }
        private val playerId = id
        private val path = slot?.let { if (decoder) "decoder/$it" else "player/$it" } ?: "events/$id"
        private val channel = EventChannel(messenger, "dev.streamaudio/$path")
        private var sink: EventChannel.EventSink? = null
        init { channel.setStreamHandler(this) }
        override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
            sink = events
            events.success(mapOf(
                "type" to "ready", "playerId" to playerId, "pcmMarkers" to true, "sequenceDecoder" to true,
                "maxPendingPcmBoundaries" to PcmOutput.MAX_PENDING_PCM_BOUNDARIES,
            ))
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
