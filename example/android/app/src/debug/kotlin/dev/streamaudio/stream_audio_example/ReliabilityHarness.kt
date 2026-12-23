package dev.streamaudio.stream_audio_example

import android.app.Activity
import android.view.WindowManager
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRouting
import android.media.AudioTrack
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import dev.streamaudio.stream_audio_android.StreamAudioAndroidPlugin

/** Debug/profile example only: exercise native lifecycle and report process resources. */
object ReliabilityHarness {
    // 仅保留 8 秒测试夹具的未播放尾部。三代输出分别在自己的 worker 上检查。
    private class ReplayCheck {
        private var reference: ByteArray? = null

        @Synchronized
        fun compare(generation: Long, played: Long, ring: ByteArray, bytes: Int): Int {
            check(bytes in 1..ring.size && generation in 1L..3L) { "generation=$generation bytes=$bytes capacity=${ring.size}" }
            if (generation == 1L) {
                check(bytes == 768000 + 960 && played in 264000L until 305536L) { "Initial bytes=$bytes played=$played" }
                reference = ring.copyOfRange(played.toInt() * 2, 768000)
            }
            val expected = checkNotNull(reference)
            if (generation > 1) {
                check(played == 0L) { "Unexpected progress $played on generation $generation" }
                check(bytes == expected.size + if (generation == 2L) 960 else 0) { "Generation $generation bytes=$bytes reference=${expected.size}" }
                check(expected.contentEquals(ring.copyOf(expected.size))) { "Replay bytes differ at generation $generation" }
            }
            if (generation < 3) {
                check((bytes - 960 until bytes).all { ring[it].toLong() == generation }) { "Missing successor $generation" }
            } else {
                reference = null
            }
            return expected.size
        }
    }

    // 仅在调试宿主的输出线程检查真实缓冲或注入路由。
    private fun inspectOutput(host: FlutterEngine, result: MethodChannel.Result, expected: ByteArray? = null, reference: java.io.File? = null, routeProbe: String? = null, waveCursor: Boolean = false, waveRefill: Boolean = false, retireDrainedAac: Boolean = false, replay: ReplayCheck? = null) {
        fun Any.field(name: String) = javaClass.getDeclaredField(name).apply { isAccessible = true }
        fun Any.read(name: String) = checkNotNull(field(name).get(this))
        fun failure(error: Exception) = result.error("routeCapture", error.toString(), error.stackTrace.firstOrNull()?.toString())
        try {
            val plugin = checkNotNull(host.plugins.get(StreamAudioAndroidPlugin::class.java))
            // 一个序列还有独立的解码连接，只有物理输出持有 AudioTrack。
            val marker = if (retireDrainedAac) "codec" else "track"
            val outputs = (plugin.read("players") as Map<*, *>).values.filterNotNull()
                .mapNotNull { it.field("output").get(it) }
            if (replay != null) {
                // 解码窗口属于主线程。确认窗口确实回绕，不能用加大的输出输入环代替它。
                val decoder = outputs.single { candidate -> candidate.javaClass.declaredFields.any { it.name == "window" } }
                val produced = decoder.read("produced")
                val capacity = (decoder.read("window") as ByteArray).size
                check(produced == 768000L && capacity == 305536) { "Decoder produced=$produced capacity=$capacity" }
            }
            val output = outputs.single { candidate -> candidate.javaClass.declaredFields.any { it.name == marker } }
            val worker = output.read("worker") as Handler
            val main = Handler(Looper.getMainLooper())
            if (routeProbe == "lateFreezeLoss" || routeProbe == "stableFreeze") {
                // 仅在调试宿主短暂挡住主线程，让同一 worker 在游标取样后先处理通知。
                val gate = java.util.concurrent.CountDownLatch(1)
                var problem: Exception? = null
                // 如果探针自身失败，外层已经回复错误，丢弃随后到达的游标回复。
                var verified = false
                val reply = object : MethodChannel.Result {
                    override fun success(value: Any?) { if (verified) result.success(value) }
                    override fun error(code: String, message: String?, details: Any?) {
                        if (verified) result.error(code, message, details)
                    }
                    override fun notImplemented() { if (verified) result.notImplemented() }
                }
                output.javaClass.getMethod("call", String::class.java, ByteArray::class.java,
                    MethodChannel.Result::class.java).invoke(output, "freezePcm", null, reply)
                check(worker.post {
                    try {
                        check(output.read("paused") == true && output.read("started") == false)
                        check(output.field("freeze").get(output) == null)
                        if (routeProbe == "lateFreezeLoss") {
                            val track = output.read("track") as AudioTrack
                            val route = output.read("route")
                            route.field("routeId").set(route, -1)
                            val listener = output.read("routing") as AudioRouting.OnRoutingChangedListener
                            listener.onRoutingChanged(track)
                            check(output.field("track").get(output) == null)
                        }
                    } catch (e: Exception) { problem = e }
                    finally { gate.countDown() }
                })
                check(gate.await(2, java.util.concurrent.TimeUnit.SECONDS))
                problem?.let { throw it }
                verified = true
                return
            }
            check(worker.post {
                try {
                    if (retireDrainedAac) {
                        // 在解码线程停用已排空的真实解码器，恢复播放只能消费剩余 PCM。
                        check(output.read("kind") == "aacPackets" && output.read("paused") == true)
                        if (output.read("eofForwarded") != true) {
                            main.post { result.success(false) }
                            return@post
                        }
                        check(output.read("eosReceived") == true && output.read("transferring") == false)
                        check(output.read("decodedFrames") == 9216L)
                        (output.read("codec") as android.media.MediaCodec).stop()
                        main.post { result.success(true) }
                        return@post
                    }
                    val track = output.read("track") as AudioTrack
                    if (replay != null) {
                        check(output.read("paused") == true && output.field("pending").get(output) == null)
                        check(output.read("frame") == 2 && output.read("rate") == 48000)
                        val played = output.read("played") as Long
                        val head = track.playbackHeadPosition.toLong()
                        check(head == played) { "Playback head=$head played=$played" }
                        val bytes = output.read("totalBytes") as Long
                        val written = output.read("written") as Long
                        val queued = output.read("size") as Int
                        check(bytes == written * 2 + queued) { "Bytes=$bytes written=$written queued=$queued" }
                        val matched = replay.compare(output.read("generation") as Long, played,
                            output.read("ring") as ByteArray, bytes.toInt())
                        main.post { result.success(matched) }
                        return@post
                    }
                    if (waveRefill) {
                        // 补写期间 AudioTrack 可能只接收了部分帧，记录实际写入量和播放头。
                        check(output.read("rate") == 48000 && output.read("frame") == 2)
                        val written = output.read("written") as Long
                        val head = track.playbackHeadPosition
                        val underruns = track.underrunCount
                        check(written in 12575L..24000L && head.toLong() in 0L..written)
                        main.post { result.success(listOf(head, written, underruns)) }
                        return@post
                    }
                    if (waveCursor) {
                        // 只读专用波形夹具的播放头。全部帧已提交，不在自然排空后读欠载。
                        check(output.read("written") == 24000L && output.read("rate") == 48000)
                        check(track.playState == AudioTrack.PLAYSTATE_PLAYING)
                        val head = track.playbackHeadPosition
                        val underruns = track.underrunCount
                        check(track.playbackHeadPosition < 24000)
                        main.post { result.success(listOf(head, underruns)) }
                        return@post
                    }
                    if (reference != null) {
                        // 只对测试夹具逐文件导出未绕回的原生 PCM，不经过 Dart 音频通道。
                        check(output.read("paused") == true && output.read("played") == 0L)
                        check(output.read("frame") == 2 && output.read("rate") == 48000)
                        val ring = output.read("ring") as ByteArray
                        val bytes = output.read("totalBytes") as Long
                        check(bytes > 0 && bytes <= ring.size && output.field("pending").get(output) == null)
                        check((output.read("boundaries") as Collection<*>).single() == bytes / 2)
                        reference.outputStream().use { it.write(ring, 0, bytes.toInt()) }
                        main.post { result.success(bytes) }
                        return@post
                    }
                    if (expected != null) {
                        // 单次预填未绕环，已交给 AudioTrack 的前缀仍可直接核对。
                        check(output.read("paused") == true && output.read("played") == 0L)
                        val ring = output.read("ring") as ByteArray
                        check(expected.size <= ring.size && (output.read("totalBytes") as Long) <= expected.size)
                        val written = output.read("written") as Long
                        if (written * 2 == expected.size.toLong()) {
                            check(output.read("frame") == 2 && output.read("size") == 0)
                            check(expected.contentEquals(ring.copyOf(expected.size)))
                            check(track.playbackHeadPosition == 0)
                        }
                        main.post { result.success(written) }
                        return@post
                    }
                    val listener = output.read("routing") as AudioRouting.OnRoutingChangedListener
                    val route = output.read("route")
                    val baseline = route.field("routeId")
                    if (routeProbe == "freezeLoss") {
                        check(output.field("freeze").get(output) != null) { "No pending freeze" }
                    } else if (routeProbe != null) {
                        val value = when (routeProbe) {
                            "detach" -> {
                                check(output.read("paused") == true)
                                track.removeOnRoutingChangedListener(listener)
                                baseline.set(route, null)
                                null
                            }
                            "inspect" -> {
                                check(track.playState == AudioTrack.PLAYSTATE_PLAYING)
                                val actual = checkNotNull(track.routedDevice).id
                                mapOf("actual" to actual, "baseline" to baseline.get(route))
                            }
                            "stallTrack" -> {
                                // 保持插件运行，只暂停测试轨道，模拟设备不再推进播放头。
                                check(track.playState == AudioTrack.PLAYSTATE_PLAYING)
                                check(output.read("running") == true && output.read("paused") == false)
                                track.removeOnRoutingChangedListener(listener)
                                track.pause()
                                null
                            }
                            "stalePlaying" -> {
                                check(track.playState == AudioTrack.PLAYSTATE_PLAYING)
                                check(baseline.get(route) == checkNotNull(track.routedDevice).id)
                                // 不发送路由通知。只替换这条测试轨的基线，保留真实设备查询。
                                track.removeOnRoutingChangedListener(listener)
                                baseline.set(route, -1)
                                null
                            }
                            "replace" -> {
                                check(output.read("paused") == true)
                                baseline.set(route, -1)
                                null
                            }
                            else -> error("Unknown route probe")
                        }
                        main.post { result.success(value) }
                        return@post
                    }
                    baseline.set(route, -1)
                    listener.onRoutingChanged(track)
                    listener.onRoutingChanged(track)
                    check(output.field("track").get(output) == null && output.field("pending").get(output) == null)
                    check(output.field("freeze").get(output) == null)
                    main.post { result.success(null) }
                } catch (e: Exception) { main.post { failure(e) } }
            })
        } catch (e: Exception) { failure(e) }
    }

    // 整段只写一次，两个相同信号之间也没有任何应用层回调或追加供给。
    private fun playWaveControl(signal: ByteArray, result: MethodChannel.Result) {
        val main = Handler(Looper.getMainLooper())
        Thread {
            try {
                check(signal.size == 48000)
                val gap = 9600
                val bytes = ByteArray(2 * signal.size + 3 * gap)
                signal.copyInto(bytes, gap)
                signal.copyInto(bytes, signal.size + 2 * gap)
                val track = AudioTrack.Builder()
                    .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                    .setAudioFormat(AudioFormat.Builder().setSampleRate(48000)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                    .setTransferMode(AudioTrack.MODE_STREAM).setBufferSizeInBytes(bytes.size).build()
                val underruns: Int
                try {
                    check(track.write(bytes, 0, bytes.size, AudioTrack.WRITE_NON_BLOCKING) == bytes.size)
                    check(track.playbackHeadPosition == 0)
                    track.play()
                    val limit = android.os.SystemClock.uptimeMillis() + 5000
                    // 在尾部静音中读计数，避免自然耗尽后的空读影响判定。
                    while (track.playbackHeadPosition < (bytes.size - gap) / 2) {
                        check(android.os.SystemClock.uptimeMillis() < limit)
                        Thread.sleep(5)
                    }
                    underruns = track.underrunCount
                    check(track.playbackHeadPosition < bytes.size / 2)
                } finally {
                    track.release()
                }
                main.post { result.success(underruns) }
            } catch (e: Exception) {
                main.post { result.error("waveControl", e.toString(), null) }
            }
        }.start()
    }

    @JvmStatic fun install(host: FlutterEngine, context: Context) {
        var dataEngine: FlutterEngine? = null
        val replay = ReplayCheck()
        (context as? Activity)?.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        MethodChannel(host.dartExecutor.binaryMessenger, "dev.streamaudio/example-reliability").setMethodCallHandler { call, result ->
            if (call.method == "playWaveControl") {
                playWaveControl(call.arguments as ByteArray, result)
                return@setMethodCallHandler
            }
            if (call.method == "checkReplayWindow") {
                inspectOutput(host, result, replay = replay)
                return@setMethodCallHandler
            }
            if (call.method == "saveWaveReference") {
                val index = call.arguments as Int
                if (index !in 0..7) result.error("invalidInput", "Unknown fixture", null)
                else inspectOutput(host, result, reference = context.filesDir.resolve("wave-$index.s16le"))
                return@setMethodCallHandler
            }
            if (call.method == "retireDrainedAac") {
                inspectOutput(host, result, retireDrainedAac = true)
                return@setMethodCallHandler
            }
            if (call.method == "waveRefill") {
                inspectOutput(host, result, waveRefill = true)
                return@setMethodCallHandler
            }
            if (call.method == "waveCursor") {
                inspectOutput(host, result, waveCursor = true)
                return@setMethodCallHandler
            }
            if (call.method == "checkWavePrefill") {
                inspectOutput(host, result, call.arguments as ByteArray)
                return@setMethodCallHandler
            }
            if (call.method == "probeRouteBaseline") {
                inspectOutput(host, result, routeProbe = call.arguments as String)
                return@setMethodCallHandler
            }
            if (call.method == "routeChanged") {
                inspectOutput(host, result)
                return@setMethodCallHandler
            }
            if (call.method == "dataEngineCreate") {
                if (dataEngine != null) { result.error("busy", "Data engine already exists", null); return@setMethodCallHandler }
                val engine = FlutterEngine(context.applicationContext, null, false)
                dataEngine = engine
                val plugin = StreamAudioAndroidPlugin()
                engine.plugins.add(plugin)
                plugin.onMethodCall(MethodCall("create", mapOf("protocol" to 1, "nativeData" to true)), result)
                return@setMethodCallHandler
            }
            if (call.method == "dataEngineDestroy") {
                dataEngine?.destroy(); dataEngine = null
                result.success(null)
                return@setMethodCallHandler
            }
            if (call.method == "resources") {
                result.success(mapOf(
                    "processCpuUs" to android.os.Process.getElapsedCpuTime() * 1000L,
                    "nativeAllocatedBytes" to android.os.Debug.getNativeHeapAllocatedSize(),
                    "workers" to Thread.getAllStackTraces().keys.count { it.isAlive && it.name.startsWith("stream-audio-") }
                ))
                return@setMethodCallHandler
            }
            if (call.method == "collectJava") {
                System.gc()
                System.runFinalization()
                result.success(null)
                return@setMethodCallHandler
            }
            if (call.method != "detach") { result.notImplemented(); return@setMethodCallHandler }
            val args = call.arguments as Map<*, *>
            val kind = args["kind"] as String
            val bytes = args["bytes"] as ByteArray
            val main = Handler(Looper.getMainLooper())
            fun workers() = Thread.getAllStackTraces().keys.count { it.isAlive && it.name.startsWith("stream-audio-") }
            val before = workers()
            val engine = FlutterEngine(context.applicationContext, null, false)
            val plugin = StreamAudioAndroidPlugin()
            engine.plugins.add(plugin)
            var finished = false
            var destroyed = false
            var pending = false
            var cancelled = false
            var writes = 0
            fun fail(code: String, message: String?) {
                if (finished) return
                finished = true
                if (!destroyed) { destroyed = true; engine.destroy() }
                result.error(code, message, null)
            }
            fun completion(next: (Any?) -> Unit) = object : MethodChannel.Result {
                override fun success(value: Any?) { if (!finished) next(value) }
                override fun error(code: String, message: String?, details: Any?) { fail(code, message) }
                override fun notImplemented() { fail("testFailure", "Missing operation") }
            }
            plugin.onMethodCall(MethodCall("create", mapOf("protocol" to 1)), completion { id ->
                val base = mapOf("playerId" to id, "generation" to 1L)
                val input = if (kind == "pcm") mapOf("kind" to kind, "sampleRate" to 24000, "channels" to 1, "sampleFormat" to "s16le", "layout" to "interleaved") else mapOf("kind" to kind)
                val config = mapOf("input" to input, "startPaused" to true, "audioSessionPolicy" to "external", "buffers" to mapOf(
                    "maxWriteBytes" to 8192, "inputCapacityBytes" to 8192, "maxPacketsPerWrite" to 64,
                    "decodedCapacityUs" to 500000, "startupWatermarkUs" to 60000, "resumeWatermarkUs" to 120000))
                plugin.onMethodCall(MethodCall("open", base + ("config" to config)), completion {
                    fun feed() {
                        if (destroyed || finished) return
                        if (++writes > 1000) { fail("testFailure", "Paused input never applied backpressure"); return }
                        pending = true
                        plugin.onMethodCall(MethodCall("write", base + ("bytes" to bytes)), object : MethodChannel.Result {
                            override fun success(value: Any?) { pending = false; main.post { feed() } }
                            override fun error(code: String, message: String?, details: Any?) {
                                pending = false
                                if (destroyed && code == "cancelled") cancelled = true else fail(code, message)
                            }
                            override fun notImplemented() { fail("testFailure", "Missing write") }
                        })
                    }
                    feed()
                    main.postDelayed({
                        if (!finished) {
                            val peak = workers()
                            if (!pending || peak <= before) { fail("testFailure", "No blocked native writer before detach") }
                            else {
                                destroyed = true; engine.destroy()
                                var attempts = 0
                                fun verify() {
                                    if (finished) return
                                    val after = workers()
                                    if (cancelled && after <= before) {
                                        finished = true
                                        result.success(mapOf("before" to before, "peak" to peak, "after" to after, "cancelled" to cancelled, "writes" to writes))
                                    } else if (++attempts >= 100) fail("testFailure", "Detach did not cancel writer/release workers: before=$before after=$after cancelled=$cancelled")
                                    else main.postDelayed({ verify() }, 50)
                                }
                                verify()
                            }
                        }
                    }, 500)
                })
            })
        }
    }
}
