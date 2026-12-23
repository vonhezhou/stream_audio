package dev.streamaudio.stream_audio_android

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRouting
import android.media.AudioTrack
import android.os.Handler
import android.os.HandlerThread
import io.flutter.plugin.common.MethodChannel

/** All queue and AudioTrack operations run on one non-realtime worker. */
internal class PcmOutput(private val generation: Long, config: Map<*, *>,
                         private val event: (Map<String, Any>) -> Unit) : NativeOutput {
    private val main = AudioCallbacks()
    private val thread = HandlerThread("stream-audio-$generation").apply { start() }
    private val worker = Handler(thread.looper)
    private val input = config["input"] as Map<*, *>
    private val limits = config["buffers"] as Map<*, *>
    private val rate = (input["sampleRate"] as Number).toInt()
    private val channels = (input["channels"] as Number).toInt()
    private val frame = channels * 2
    private var decodedWrite = false
    private val boundedDecodedInput = config["boundedDecodedInput"] == true
    private val maxWrite = (limits["maxWriteBytes"] as Number).toInt()
    private val capacity = (limits["inputCapacityBytes"] as Number).toInt()
    private val decoded = framesForMicros((limits["decodedCapacityUs"] as Number).toLong(), rate)
    private val startup = framesForMicros((limits["startupWatermarkUs"] as Number).toLong(), rate).toLong()
    private val resume = framesForMicros((limits["resumeWatermarkUs"] as Number).toLong(), rate).toLong()
    private var ring = ByteArray(capacity)
    private var writeInFlight = false // Accessed only on Flutter main thread.
    private var head = 0
    private var size = 0
    private var pendingOffset = 0
    private var pending: Pair<ByteArray, MethodChannel.Result>? = null
    private var track: AudioTrack? = null
    private val route = OutputRoute(rate)
    private val routing = AudioRouting.OnRoutingChangedListener { source ->
        if (!closed) checkRoute(source, notified = true)
    }

    private fun checkRoute(source: AudioRouting, notified: Boolean, command: MethodChannel.Result? = null) {
        fun invalidate(code: String, message: String) {
            fail(code, message)
            if (command != null) error(command, code, message)
        }
        val current = try {
            source.routedDevice?.id
        } catch (e: RuntimeException) {
            invalidate("nativeFailure", "Cannot read audio route: $e")
            return
        }
        if (route.changed(current, notified)) {
            invalidate("routeChanged", "Audio output route changed; open a new stream")
        }
    }

    private val progress = OutputGuard()
    private var paused = config["startPaused"] == true
    private val boundaries = java.util.ArrayDeque<Long>()
    private var ended = false
    private var closed = false
    private var running = false
    private var started = false
    private var written = 0L
    private var played = 0L
    // 工作线程取样后到主线程回复前，路由通知仍可能使本代输出失效。
    @Volatile private var failure: Pair<String, String>? = null
    private var freeze: Pair<FreezeCursor, MethodChannel.Result>? = null
    private var wraps = 0L
    private var lastHead = 0L
    private var tailPadding = 0L
    private var minimumStartFrames = 1
    private var totalBytes = 0L
    private var lastState = ""
    private var lastEvent = 0L

    override fun open(result: MethodChannel.Result) { worker.post {
        try {
            val mask = if (channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
            val minimum = AudioTrack.getMinBufferSize(rate, mask, AudioFormat.ENCODING_PCM_16BIT)
            check(minimum > 0) { "Unsupported output format" }
            track = AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                .setAudioFormat(AudioFormat.Builder().setSampleRate(rate).setChannelMask(mask)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                .setTransferMode(AudioTrack.MODE_STREAM).setBufferSizeInBytes(maxOf(minimum, frame * decoded)).build()
            check(track!!.state == AudioTrack.STATE_INITIALIZED)
            // API 31+: permit short EOF tails without filling a device's startup threshold.
            if (android.os.Build.VERSION.SDK_INT >= 31) {
                track!!.setStartThresholdInFrames(1)
            } else {
                // 暂停时使用完整预填容量。它通常远大于设备实际允许的最小起播缓冲。
                val output = track!!
                minimumStartFrames = output.setBufferSizeInFrames(1)
                check(minimumStartFrames > 0) { "Cannot query AudioTrack minimum buffer" }
                check(output.setBufferSizeInFrames(decoded) > 0) { "Cannot restore AudioTrack buffer" }
            }
            track!!.addOnRoutingChangedListener(routing, worker)
            reply(result)
            tick.run()
        } catch (e: Exception) { error(result, "nativeFailure", e.toString()); shutdown() }
    } }

    override fun call(method: String, bytes: ByteArray?, incoming: MethodChannel.Result) {
        val writing = method == "write" || method == "writeDecoded"
        val limit = if (method == "writeDecoded") 65536 else maxWrite
        if (writing) {
            if (bytes == null || bytes.size > limit) { incoming.error(if (bytes == null) "invalidInput" else "inputTooLarge", "Invalid PCM write", null); return }
            if (writeInFlight) { incoming.error("busy", "Write pending", null); return }
            writeInFlight = true
        }
        val result = object : MethodChannel.Result {
            private var delivered = false
            override fun success(value: Any?) { if (delivered) return; delivered = true; if (writing) writeInFlight = false; incoming.success(value) }
            override fun error(code: String, message: String?, details: Any?) { if (delivered) return; delivered = true; if (writing) writeInFlight = false; incoming.error(code, message, details) }
            override fun notImplemented() { if (delivered) return; delivered = true; if (writing) writeInFlight = false; incoming.notImplemented() }
        }
        worker.post {
        if (closed) { error(result, "inputClosed", "Stream ended"); return@post }
        try {
            when (method) {
                "write", "writeDecoded" -> {
                    decodedWrite = method == "writeDecoded"
                    if (ended) { error(result, "inputClosed", "EOF accepted"); return@post }
                    if (bytes == null) { error(result, "invalidInput", "Expected PCM bytes"); return@post }
                    if (bytes.size > limit) { error(result, "inputTooLarge", "Write exceeds limit"); return@post }
                    if (pending != null) { error(result, "busy", "Write pending"); return@post }
                    pending = bytes to result
                    admit()
                }
                "resume" -> { if (freeze == null) paused = false; reply(result) }
                "pause", "freezePcm" -> {
                    val freezing = method == "freezePcm"
                    if (freezing && freeze != null) { error(result, "busy", "Freeze pending"); return@post }
                    // 暂停后可能读不到设备。先复核运行中的路由，避免暂停后撤销时交付旧游标。
                    if (running) {
                        track?.let { checkRoute(it, notified = false, command = result) }
                        if (closed) return@post
                    }
                    paused = true
                    track?.let { pauseForRefill(it) }
                    if (freezing) {
                        freeze = FreezeCursor(android.os.SystemClock.uptimeMillis(), played) to result
                    } else {
                        reply(result)
                    }
                }
                "markPcm" -> {
                    if (ended || pending != null || totalBytes % frame != 0L || boundaries.size >= MAX_PENDING_PCM_BOUNDARIES) {
                        error(result, "invalidInput", "Invalid PCM boundary"); return@post
                    }
                    // API 24–30 极短音频可能达不到设备实际起播门槛，保留旧 EOF 补齐路径。
                    val available = written - played + size / frame
                    if (android.os.Build.VERSION.SDK_INT < 31 && !running &&
                        available in 1L until minimumStartFrames.toLong()) {
                        main.post { result.success(false) }
                        return@post
                    }
                    boundaries.addLast(totalBytes / frame)
                    reply(result)
                }
                "endInput" -> {
                    if (pending != null) { error(result, "busy", "Write pending"); return@post }
                    ended = true
                    if (totalBytes % frame != 0L) {
                        error(result, "truncatedInput", "Incomplete PCM frame")
                        fail("truncatedInput", "Incomplete PCM frame"); return@post
                    }
                    reply(result)
                }
                else -> error(result, "invalidInput", "PCM accepts byte writes only")
            }
            pump()
        } catch (e: Exception) { error(result, "nativeFailure", e.toString()); fail("nativeFailure", e.toString()) }
    } }

    private fun admit() {
        val p = pending ?: return
        val free = if (boundedDecodedInput || decodedWrite) minOf(capacity - size, (decoded - (written - played)).toInt() * frame - size).coerceAtLeast(0) else capacity - size
        val count = minOf(p.first.size - pendingOffset, free)
        for (i in pendingOffset until pendingOffset + count) { ring[(head + size) % capacity] = p.first[i]; size++ }
        totalBytes += count; pendingOffset += count
        if (pendingOffset == p.first.size) { pending = null; pendingOffset = 0; reply(p.second) }
    }
    private val tick = object : Runnable {
        override fun run() {
            if (closed) return
            try { pump() } catch (e: Exception) { fail("nativeFailure", e.toString()) }
            if (!closed) {
                // 仅用 AudioTrack 已接管且尚未播放的内容估算余量。保持至少
                // 四个检查周期，短缓冲、起播和排空仍按原节奏检查。
                val ahead = written - played
                val delay = if (running && !ended && ahead * 1000 >= rate * 120L) 30L else 10L
                worker.postDelayed(this, delay)
            }
        }
    }
    private fun pauseForRefill(t: AudioTrack) {
        t.pause()
        // 旧系统播放时缩小了有效缓冲。暂停或断供后恢复预填空间，否则小输入环
        // 加上起播缓冲可能达不到续播水位，导致写入和播放互相等待。
        if (running && android.os.Build.VERSION.SDK_INT < 31) {
            check(t.setBufferSizeInFrames(decoded) > 0) { "Cannot restore AudioTrack buffer" }
        }
        running = false
    }

    private fun pump() {
        val t = track ?: return
        val raw = t.playbackHeadPosition.toLong() and 0xffffffffL
        if (raw < lastHead) wraps += 1L shl 32
        val cursor = wraps + raw
        val consumed = minOf(written, cursor)
        // 暂停 AudioTrack 后可能读不到路由。先核对，再归还段末进度或报告排空。
        if (running) {
            // 未封口也会因断供停轨，剩余半帧不能续播。迟到的 EOF 不能确认旧设备进度。
            val depleted = consumed == written && size < frame
            val atBoundary = boundaries.isNotEmpty() && consumed >= boundaries.first
            if (route.needsCheck(cursor, consumed > 0 && (atBoundary || depleted))) {
                checkRoute(t, notified = false)
                if (closed) return
            }
        }
        lastHead = raw
        played = consumed
        // 撤销旧代时只采样播放头，不再把下一批送进 AudioTrack。
        freeze?.let { (cursor, result) ->
            if (!started || cursor.ready(android.os.SystemClock.uptimeMillis(), played, written)) {
                freeze = null
                val frames = played
                main.post {
                    val reason = failure
                    // 失败事件已入队。命令错误排在事件之后，不能交付旧游标。
                    if (reason == null) result.success(frames)
                    else error(result, reason.first, reason.second)
                }
            }
            return
        }
        admit()
        var outstanding = written - played
        if (running && outstanding == 0L && size < frame) pauseForRefill(t)
        // Transfer only complete frames; the ring retains 0..frame-1 residual bytes.
        val n = minOf(size / frame, (decoded - outstanding).toInt(), maxOf(1, rate / 20)) * frame
        if (n > 0) {
            val block = ByteArray(n) { ring[(head + it) % capacity] }
            val accepted = t.write(block, 0, n, AudioTrack.WRITE_NON_BLOCKING)
            check(accepted >= 0 && accepted % frame == 0) { "AudioTrack write: $accepted" }
            head = (head + accepted) % capacity; size -= accepted
            written += accepted / frame
            outstanding = written - played
            admit()
        }
        // 旧系统的有效缓冲仍可能大于短尾，仅 EOF 补静音，且不计入内容进度。
        if (android.os.Build.VERSION.SDK_INT < 31 && ended && size == 0 && written > 0) {
            val needed = (t.bufferSizeInFrames.toLong() - outstanding - tailPadding).coerceAtLeast(0)
            if (needed > 0) {
                val padding = ByteArray(minOf(needed, maxOf(1, rate / 20).toLong()).toInt() * frame)
                val accepted = t.write(padding, 0, padding.size, AudioTrack.WRITE_NON_BLOCKING)
                check(accepted >= 0 && accepted % frame == 0) { "AudioTrack padding: $accepted" }
                tailPadding += accepted / frame
            }
        }
        while (boundaries.isNotEmpty() && played >= boundaries.first) {
            boundaries.removeFirst()
            lastState = ""
        }
        val available = outstanding + size / frame
        val watermark = if (started) resume else startup
        if (!paused && !running && available > 0 && (ended || boundaries.isNotEmpty() || available >= watermark)) {
            // API 24–30 默认需填满 AudioTrack 才播放，按本次起播或续播水位限制门槛。
            if (android.os.Build.VERSION.SDK_INT < 31) {
                // 有边界时短段无需等到正常水位，但也不能把有效缓冲设得比可用帧多。
                val target = if (boundaries.isEmpty()) watermark.coerceAtLeast(1).toInt()
                    else minOf(watermark.coerceAtLeast(1).toInt(), available.toInt())
                check(t.setBufferSizeInFrames(target) > 0) { "Cannot set AudioTrack start buffer" }
            }
            t.play(); running = true; started = true
            route.onPlay(cursor)
            checkRoute(t, notified = false)
            if (closed) return
        }
        if (ended && size == 0 && outstanding == 0L) {
            emit("completed"); shutdown(); return
        }
        val now = android.os.SystemClock.uptimeMillis()
        // 未封口时只在起播后有写入等待容量时计时，预填和网络断供不算停滞。
        val blocked = running && pending != null
        if (progress.stalled(now, played, ended || boundaries.isNotEmpty(), paused, blocked)) {
            fail("outputStalled", "No playback progress for 10 seconds"); return
        }
        emit(if (paused) "paused" else if (ended) "draining" else if (running) "playing" else "buffering")
    }
    private fun emit(state: String, code: String? = null, message: String? = null) {
        val now = android.os.SystemClock.uptimeMillis()
        if (state == lastState && now - lastEvent < 100) return
        lastState = state; lastEvent = now
        val data = mutableMapOf<String, Any>("type" to "snapshot", "generation" to generation,
            "state" to state, "positionUs" to played * 1000000 / rate,
            "bufferedUs" to if (state == "failed" || state == "completed") 0L else (written - played + size / frame) * 1000000 / rate)
        if (code != null) { data["errorCode"] = code; data["errorMessage"] = message ?: code }
        main.post { event(data) }
    }
    private fun fail(code: String, message: String) {
        emit("failed", code, message)
        failure = code to message
        shutdown()
    }
    private fun reply(r: MethodChannel.Result) { main.post { r.success(null) } }
    private fun error(r: MethodChannel.Result, code: String, message: String) { main.post { r.error(code, message, null) } }
    private fun shutdown() {
        if (closed) return
        closed = true
        worker.removeCallbacks(tick)
        freeze?.let { error(it.second, "cancelled", "Stream stopped") }; freeze = null
        pending?.let { error(it.second, "cancelled", "Stream stopped") }; pending = null
        track?.let { it.removeOnRoutingChangedListener(routing); try { it.pause(); it.flush() } catch (_: IllegalStateException) { /* Already invalidated by the audio service. */ } finally { it.release() } }; track = null
        size = 0; ring = ByteArray(0)
        // Keep worker available for the eventual stop/dispose acknowledgement.
    }
    override fun dispose(done: (() -> Unit)?) { worker.post { shutdown(); thread.quitSafely(); if (done != null) main.post(done) } }

    companion object {
        const val MAX_PENDING_PCM_BOUNDARIES = 3

        internal fun framesForMicros(micros: Long, rate: Int): Int = (micros * rate / 1_000_000L).toInt()
        fun validate(config: Map<*, *>): String? {
            if (config["audioSessionPolicy"] != null && config["audioSessionPolicy"] != "external") return "unsupportedFormat"
            val i = config["input"] as? Map<*, *> ?: return "invalidInput"
            if (i["kind"] != "pcm") return "unsupportedFormat"
            val b = config["buffers"] as? Map<*, *> ?: return "invalidInput"
            fun number(m: Map<*, *>, k: String) = (m[k] as? Number)?.toLong() ?: -1
            val rate = number(i, "sampleRate"); val channels = number(i, "channels")
            val max = number(b, "maxWriteBytes"); val cap = number(b, "inputCapacityBytes")
            val decoded = number(b, "decodedCapacityUs")
            if (rate !in 8000..192000 || channels !in 1..2 || i["sampleFormat"] != "s16le" || i["layout"] != "interleaved" ||
                max !in 1..1048576 || cap < max || cap > 16777216 || decoded !in 1..5000000 ||
                number(b, "startupWatermarkUs") !in 0..decoded || number(b, "resumeWatermarkUs") !in 0..decoded ||
                decoded * rate < 1000000 || cap < channels * 2) return "invalidInput"
            return null
        }
    }
}
