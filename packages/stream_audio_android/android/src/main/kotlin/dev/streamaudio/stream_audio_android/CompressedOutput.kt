package dev.streamaudio.stream_audio_android

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer

/** Incremental decoder, with one PCM transfer outstanding and bounded compressed input. */
internal class CompressedOutput(private val generation: Long, private val config: Map<*, *>,
                                private val event: (Map<String, Any>) -> Unit) : NativeOutput {
    private val main = Handler(Looper.getMainLooper())
    private val thread = HandlerThread("stream-audio-codec-$generation").apply { start() }
    private val worker = Handler(thread.looper)
    private val kind = (config["input"] as Map<*, *>)["kind"] as String
    private val limits = config["buffers"] as Map<*, *>
    private val maxWrite = (limits["maxWriteBytes"] as Number).toInt()
    private val capacity = (limits["inputCapacityBytes"] as Number).toInt()
    private val rawFormat = when (kind) {
        "aacPackets" -> AacConfig.parse((config["input"] as Map<*, *>)["asc"] as? ByteArray)
        "opusPackets" -> EncodedFormat(48000, ((config["input"] as Map<*, *>)["channels"] as Number).toInt(), 0)
        else -> null
    }
    private var opusHandle = 0L
    private val packetLimit = if (kind == "opusPackets") 65536 else 8192
    private val packets = AacPacketQueue()
    private val parser = CompressedFramer(kind, if (rawFormat == null) capacity else 1)
    private var pendingPackets: Pair<List<ByteArray>, MethodChannel.Result>? = null
    private var pending: Pair<ByteArray, MethodChannel.Result>? = null
    private var offset = 0
    private var writeBusy = false // main thread
    @Volatile private var closed = false
    private var ended = false
    private var paused = config["startPaused"] == true
    private var codec: MediaCodec? = null
    private var packet: EncodedPacket? = null
    private val freeInputs = java.util.ArrayDeque<Int>()
    private val inputBytes = mutableMapOf<Int, Int>()
    private var timestamp = 0L
    private var eosSent = false
    private var eosReceived = false
    private var pcmReady = false
    private var pcmOpening = false
    private var transferring = false
    private var pcm: PcmOutput? = null // main thread
    private val progress = OutputGuard()
    private var eofForwarded = false
    private var decodedFrames = 0L
    private var hash = 2166136261L
    private var peak = 0
    private var terminalSent = false // main thread
    private var diagnostics = emptyMap<String, Any>() // main thread
    private var pcmClosing = false
    private val closeWaiters = mutableListOf<() -> Unit>()

    override fun open(result: MethodChannel.Result) {
        result.success(null)
        worker.post { snapshot(if (paused) "paused" else "buffering"); tick.run() }
    }
    override fun call(method: String, bytes: ByteArray?, incoming: MethodChannel.Result) {
        if (method == "write") {
            if (rawFormat != null) { incoming.error("invalidInput", "Use writePackets for packet input", null); return }
            if (bytes == null || bytes.size > maxWrite) { incoming.error(if (bytes == null) "invalidInput" else "inputTooLarge", "Invalid encoded write", null); return }
            if (writeBusy) { incoming.error("busy", "Write pending", null); return }; writeBusy = true
        }
        val result = object : MethodChannel.Result {
            var delivered = false
            override fun success(value: Any?) { if (delivered) return; delivered = true; if (method == "write") writeBusy = false; incoming.success(value) }
            override fun error(code: String, message: String?, details: Any?) { if (delivered) return; delivered = true; if (method == "write") writeBusy = false; incoming.error(code, message, details) }
            override fun notImplemented() { error("invalidInput", "Unknown operation", null) }
        }
        worker.post {
            if (closed) { reject(result, "inputClosed", "Stream ended"); return@post }
            when (method) {
                "write" -> {
                    if (ended) { reject(result, "inputClosed", "EOF accepted"); return@post }
                    pending = bytes!! to result; admit()
                }
                "endInput" -> {
                    if (pending != null || pendingPackets != null) { reject(result, "busy", "Write pending"); return@post }
                    ended = true; reply(result)
                }
                "pause", "resume" -> {
                    paused = method == "pause"
                    main.post { if (pcm != null) pcm!!.call(method, null, result) else { result.success(null); snapshot(if (paused) "paused" else "buffering") } }
                }
                else -> { reject(result, "invalidInput", "Encoded stream accepts byte writes"); return@post }
            }
            safelyPump()
        }
    }
    override fun writePackets(packets: List<ByteArray>?, incoming: MethodChannel.Result) {
        if (rawFormat == null || packets == null || packets.any { it.isEmpty() || (kind == "aacPackets" && it.size > 1 && it[0].toInt() and 255 == 255 && it[1].toInt() and 240 == 240) }) {
            incoming.error("invalidInput", "Expected complete nonempty codec packets", null); return
        }
        if (packets.size > (limits["maxPacketsPerWrite"] as Number).toInt() || packets.any { it.size > packetLimit } || packets.sumOf { it.size.toLong() } > maxWrite) {
            incoming.error("inputTooLarge", "Packet batch exceeds limits", null); return
        }
        if (writeBusy) { incoming.error("busy", "Write pending", null); return }
        writeBusy = true
        val result = object : MethodChannel.Result {
            override fun success(value: Any?) { writeBusy = false; incoming.success(value) }
            override fun error(code: String, message: String?, details: Any?) { writeBusy = false; incoming.error(code, message, details) }
            override fun notImplemented() { error("invalidInput", "Unknown operation", null) }
        }
        worker.post {
            if (closed || ended) { reject(result, "inputClosed", "Stream ended"); return@post }
            pendingPackets = packets to result; admit(); safelyPump()
        }
    }
    private fun reply(result: MethodChannel.Result) { main.post { result.success(null) } }
    private fun reject(result: MethodChannel.Result, code: String, message: String) { main.post { result.error(code, message, null) } }
    private fun admit() {
        pendingPackets?.let { p ->
            while (offset < p.first.size && packets.offer(p.first[offset], capacity - (packet?.bytes?.size ?: 0) - inputBytes.values.sum())) offset++
            if (offset == p.first.size) { pendingPackets = null; offset = 0; reply(p.second) }
        }
        val p = pending ?: return
        offset += parser.append(p.first, offset, parser.capacity - parser.size - (packet?.bytes?.size ?: 0) - inputBytes.values.sum())
        if (offset == p.first.size) { pending = null; offset = 0; reply(p.second) }
    }
    private val tick = object : Runnable {
        override fun run() {
            if (closed) return
            safelyPump()
            if (!closed && progress.stalled(android.os.SystemClock.uptimeMillis(), timestamp + decodedFrames, ended && !eofForwarded, paused || transferring))
                fail("decoderStalled", "No decoder progress for 10 seconds after EOF")
            if (!closed) worker.postDelayed(this, 5)
        }
    }
    private fun safelyPump() {
        try { pump() } catch (e: StreamFailure) { fail(e.code, e.message ?: e.code) }
        catch (e: Exception) { fail("malformedInput", "Decoder failure: $e") }
    }
    private fun pump() {
        if (closed || transferring) return
        if (packet == null && !eosSent) { packet = if (rawFormat != null) packets.poll()?.let { EncodedPacket(it, rawFormat) } else parser.next(ended && pending == null); admit() }
        val f = rawFormat ?: parser.format
        if (rawFormat != null && !pcmOpening && packet == null) {
            if (ended && pendingPackets == null && packets.bytes == 0) { snapshot("completed"); shutdown() }
            return
        }
        if (f == null) {
            if (ended && parser.size == 0 && pending == null) { snapshot("completed"); shutdown() }
            return
        }
        if (!pcmOpening) { setup(f); return }
        if (!pcmReady) return
        if (kind == "opusPackets") {
            val p = packet
            if (p != null) {
                val data = NativeOpus.decode(opusHandle, p.bytes)
                    ?: throw StreamFailure("malformedInput", "Invalid Opus packet")
                packet = null
                transfer(data, f)
            } else if (ended && pendingPackets == null && packets.bytes == 0 && !eofForwarded) {
                eofForwarded = true
                main.post { pcm?.call("endInput", null, completion {}) }
            }
            return
        }
        val decoder = codec ?: return
        // Returned input slots release their compressed-payload budget. Retain
        // free slot IDs instead of queueing empty data or accumulating packets.
        if (!eosSent) {
            for (attempt in 0 until 32) {
                val index = decoder.dequeueInputBuffer(0)
                if (index < 0) break
                inputBytes.remove(index); freeInputs.addLast(index)
            }
        }
        admit()
        val info = MediaCodec.BufferInfo()
        val out = decoder.dequeueOutputBuffer(info, 0)
        if (out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
            val format = decoder.outputFormat
            if (format.getInteger(MediaFormat.KEY_SAMPLE_RATE) != f.rate || format.getInteger(MediaFormat.KEY_CHANNEL_COUNT) != f.channels ||
                (format.containsKey(MediaFormat.KEY_PCM_ENCODING) && format.getInteger(MediaFormat.KEY_PCM_ENCODING) != 2))
                throw StreamFailure("unsupportedFormat", "Decoder changed PCM format")
        } else if (out >= 0) {
            if (info.size > 65536 || info.size % (f.channels * 2) != 0) throw StreamFailure("nativeFailure", "Unexpected decoder output size")
            val data = ByteArray(info.size)
            if (info.size > 0) { val buffer = decoder.getOutputBuffer(out)!!; buffer.position(info.offset); buffer.get(data) }
            eosReceived = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
            decoder.releaseOutputBuffer(out, false)
            if (data.isNotEmpty()) {
                transfer(data, f)
                return
            }
        }
        if (eosReceived) {
            if (!eofForwarded) { eofForwarded = true; main.post { pcm?.call("endInput", null, completion {}) } }
            return
        }
        if (packet != null || (ended && pending == null && pendingPackets == null && packets.bytes == 0 && parser.size == 0 && !eosSent)) {
            val input = freeInputs.pollFirst() ?: -1
            if (input >= 0) {
                val p = packet
                if (p != null) {
                    val buffer = decoder.getInputBuffer(input)!!; buffer.clear()
                    if (p.bytes.size > buffer.remaining()) throw StreamFailure("unsupportedFormat", "Codec input buffer too small")
                    buffer.put(p.bytes); inputBytes[input] = p.bytes.size; decoder.queueInputBuffer(input, 0, p.bytes.size, timestamp, 0)
                    timestamp += p.format.samples * 1000000L / p.format.rate; packet = null
                } else { decoder.queueInputBuffer(input, 0, 0, timestamp, MediaCodec.BUFFER_FLAG_END_OF_STREAM); eosSent = true }
            }
        }
    }
    private fun transfer(data: ByteArray, f: EncodedFormat) {
        decodedFrames += data.size / (f.channels * 2)
        for (b in data) hash = ((hash xor (b.toLong() and 255)) * 16777619L) and 0xffffffffL
        for (i in data.indices step 2) {
            val sample = ((data[i].toInt() and 255) or (data[i + 1].toInt() shl 8)).toShort().toInt()
            peak = maxOf(peak, kotlin.math.abs(sample))
        }
        val stats = mapOf<String, Any>("decodedFrames" to decodedFrames, "pcmHash" to hash, "pcmPeak" to peak)
        transferring = true
        main.post { diagnostics = stats; pcm?.call("write", data, completion { transferring = false; safelyPump() }) }
    }
    private fun setup(f: EncodedFormat) {
        pcmOpening = true
        if (kind == "opusPackets") {
            opusHandle = NativeOpus.create(f.channels)
            if (opusHandle == 0L) throw StreamFailure("nativeFailure", "Cannot create Opus decoder")
        } else {
            val mime = if (kind == "mp3") "audio/mpeg" else "audio/mp4a-latm"
            val media = MediaFormat.createAudioFormat(mime, f.rate, f.channels)
            if (kind != "mp3") {
                val asc = (2 shl 11) or (f.aacIndex shl 7) or (f.channels shl 3)
                media.setByteBuffer("csd-0", ByteBuffer.wrap(byteArrayOf((asc shr 8).toByte(), asc.toByte())))
            }
            codec = MediaCodec.createDecoderByType(mime).also { it.configure(media, null, null, 0); it.start() }
        }
        val pcmLimits = limits.entries.associate { it.key as String to it.value }.toMutableMap()
        pcmLimits["maxWriteBytes"] = 65536; pcmLimits["inputCapacityBytes"] = 65536
        val pcmConfig = mapOf("input" to mapOf("kind" to "pcm", "sampleRate" to f.rate, "channels" to f.channels, "sampleFormat" to "s16le", "layout" to "interleaved"),
            "buffers" to pcmLimits, "startPaused" to true, "boundedDecodedInput" to true)
        PcmOutput.validate(pcmConfig)?.let { throw StreamFailure(it, "Output capacity cannot hold this format") }
        main.post {
            if (closed) return@post
            val output = PcmOutput(generation, pcmConfig) { data ->
                if (!closed) {
                    forward(data + diagnostics)
                    if (data["state"] == "failed" || data["state"] == "completed") worker.post { shutdown() }
                }
            }
            pcm = output
            output.open(completion {
                pcmReady = true
                val method = if (paused) "pause" else "resume"
                main.post { output.call(method, null, completion { safelyPump() }) }
            })
        }
    }
    private fun completion(success: () -> Unit) = object : MethodChannel.Result {
        override fun success(value: Any?) { worker.post { if (!closed) success() } }
        override fun error(code: String, message: String?, details: Any?) { worker.post { if (!closed) fail(code, message ?: code) } }
        override fun notImplemented() { error("nativeFailure", "PCM operation unavailable", null) }
    }
    private fun snapshot(state: String, code: String? = null, message: String? = null) {
        val data = mutableMapOf<String, Any>("type" to "snapshot", "generation" to generation, "state" to state, "positionUs" to 0L, "bufferedUs" to 0L)
        if (code != null) { data["errorCode"] = code; data["errorMessage"] = message ?: code }
        main.post { forward(data) }
    }
    private fun forward(data: Map<String, Any>) {
        if (terminalSent) return
        if (data["state"] in listOf("completed", "failed", "stopped")) terminalSent = true
        event(data)
    }
    private fun fail(code: String, message: String) { if (closed) return; snapshot("failed", code, message); shutdown() }
    private fun shutdown() {
        if (closed) return
        closed = true; worker.removeCallbacks(tick); freeInputs.clear(); inputBytes.clear()
        pending?.let { reject(it.second, "cancelled", "Stream stopped") }; pending = null; pendingPackets?.let { reject(it.second, "cancelled", "Stream stopped") }; pendingPackets = null; packets.clear(); packet = null; parser.clear()
        if (opusHandle != 0L) { NativeOpus.destroy(opusHandle); opusHandle = 0L }
        codec?.let { try { it.stop() } catch (_: IllegalStateException) { /* Codec may already be invalidated. */ } finally { it.release() } }; codec = null
        main.post { closePCM(null) }
    }
    private fun closePCM(done: (() -> Unit)?) {
        if (done != null) closeWaiters.add(done)
        if (pcmClosing) return
        val output = pcm
        if (output == null) { val callbacks = closeWaiters.toList(); closeWaiters.clear(); callbacks.forEach { it() }; return }
        pcmClosing = true
        output.dispose {
            pcm = null; pcmClosing = false
            val callbacks = closeWaiters.toList(); closeWaiters.clear(); callbacks.forEach { it() }
        }
    }
    override fun dispose(done: (() -> Unit)?) { worker.post {
        // Final acknowledgement must also wait for the PCM output's own worker.
        val wasClosed = closed
        if (!wasClosed) {
            closed = true; worker.removeCallbacks(tick); freeInputs.clear(); inputBytes.clear()
            pending?.let { reject(it.second, "cancelled", "Stream stopped") }; pending = null; pendingPackets?.let { reject(it.second, "cancelled", "Stream stopped") }; pendingPackets = null; packets.clear(); packet = null; parser.clear()
            if (opusHandle != 0L) { NativeOpus.destroy(opusHandle); opusHandle = 0L }
            codec?.let { try { it.stop() } catch (_: IllegalStateException) { /* Codec may already be invalidated. */ } finally { it.release() } }; codec = null
        }
        main.post { closePCM(done) }
        thread.quitSafely()
    } }

    companion object {
        fun validate(config: Map<*, *>): String? {
            val kind = (config["input"] as? Map<*, *>)?.get("kind")
            if (kind != "mp3" && kind != "adts" && kind != "aacPackets" && kind != "opusPackets") return "unsupportedFormat"
            val raw = try { when (kind) {
                "aacPackets" -> AacConfig.parse((config["input"] as Map<*, *>)["asc"] as? ByteArray)
                "opusPackets" -> {
                    val channels = ((config["input"] as Map<*, *>)["channels"] as? Number)?.toInt()
                    if (channels != 1 && channels != 2) return "invalidInput"
                    EncodedFormat(48000, channels, 0)
                }
                else -> null
            } }
                catch (e: StreamFailure) { return e.code }
            val count = ((config["buffers"] as? Map<*, *>)?.get("maxPacketsPerWrite") as? Number)?.toInt() ?: return "invalidInput"
            if (count !in 1..1024) return "invalidInput"
            val replacement = mapOf("audioSessionPolicy" to config["audioSessionPolicy"], "buffers" to config["buffers"], "input" to
                mapOf("kind" to "pcm", "sampleRate" to (raw?.rate ?: 24000), "channels" to (raw?.channels ?: 2), "sampleFormat" to "s16le", "layout" to "interleaved"))
            val error = PcmOutput.validate(replacement)
            if (error != null) return error
            if (((config["buffers"] as Map<*, *>)["inputCapacityBytes"] as Number).toInt() < (if (kind == "opusPackets") 65536 else 8192)) return "invalidInput"
            return null
        }
    }
}
