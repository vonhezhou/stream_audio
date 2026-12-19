package dev.streamaudio.stream_audio_example

import android.app.Activity
import android.view.WindowManager
import android.content.Context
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
    // 只在示例宿主模拟旧设备 ID，在输出线程调用实际注册的监听器。
    private fun injectRouteChange(host: FlutterEngine, result: MethodChannel.Result) {
        fun Any.field(name: String) = javaClass.getDeclaredField(name).apply { isAccessible = true }
        fun Any.read(name: String) = checkNotNull(field(name).get(this))
        fun failure(error: Exception) = result.error("routeCapture", error.toString(), null)
        try {
            val plugin = checkNotNull(host.plugins.get(StreamAudioAndroidPlugin::class.java))
            val player = (plugin.read("players") as Map<*, *>).values.single()
            val output = checkNotNull(player).read("output")
            val worker = output.read("worker") as Handler
            val main = Handler(Looper.getMainLooper())
            check(worker.post {
                try {
                    val track = output.read("track") as AudioTrack
                    val listener = output.read("routing") as AudioRouting.OnRoutingChangedListener
                    output.field("routeId").set(output, -1)
                    listener.onRoutingChanged(track)
                    listener.onRoutingChanged(track)
                    check(output.field("track").get(output) == null && output.field("pending").get(output) == null)
                    main.post { result.success(null) }
                } catch (e: Exception) { main.post { failure(e) } }
            })
        } catch (e: Exception) { failure(e) }
    }

    @JvmStatic fun install(host: FlutterEngine, context: Context) {
        var dataEngine: FlutterEngine? = null
        (context as? Activity)?.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        MethodChannel(host.dartExecutor.binaryMessenger, "dev.streamaudio/example-reliability").setMethodCallHandler { call, result ->
            if (call.method == "routeChanged") {
                injectRouteChange(host, result)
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
