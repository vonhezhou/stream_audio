package dev.streamaudio.stream_audio_example

import android.app.Activity
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.WindowManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/** DEBUG 宿主持有焦点；生产插件继续遵守 external 策略。 */
object InterruptionHarness {
    @JvmStatic fun install(engine: FlutterEngine, context: Context) {
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val main = Handler(Looper.getMainLooper())
        val events = mutableListOf<Map<String, Any>>()
        var capturing = false
        var injectionOnly = false
        var previousKeepScreenOn = false
        fun record(change: Int, source: String) {
            if (capturing) {
                if (events.size == 128) events.removeAt(0)
                events.add(mapOf(
                    "focusChange" to change,
                    "elapsedRealtimeMs" to SystemClock.elapsedRealtime(),
                    "source" to source
                ))
            }
        }
        val listener = AudioManager.OnAudioFocusChangeListener { change -> record(change, "system") }
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()
        val request = if (Build.VERSION.SDK_INT >= 26) {
            AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(attributes)
                .setOnAudioFocusChangeListener(listener, main)
                .setWillPauseWhenDucked(true).build()
        } else null
        @Suppress("DEPRECATION")
        fun acquire(): Int = if (Build.VERSION.SDK_INT >= 26) {
            audio.requestAudioFocus(request!!)
        } else {
            audio.requestAudioFocus(listener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN)
        }
        @Suppress("DEPRECATION")
        fun abandon() {
            if (Build.VERSION.SDK_INT >= 26) audio.abandonAudioFocusRequest(request!!)
            else audio.abandonAudioFocus(listener)
        }
        MethodChannel(engine.dartExecutor.binaryMessenger, "dev.streamaudio/example-focus")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "beginCapture" -> {
                            if (capturing && !injectionOnly) abandon()
                            events.clear()
                            if (!capturing) {
                                val flags = (context as? Activity)?.window?.attributes?.flags ?: 0
                                previousKeepScreenOn = flags and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0
                            }
                            injectionOnly = (call.arguments as? Map<*, *>)?.get("injected") == true
                            capturing = true
                            (context as? Activity)?.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            result.success(mapOf(
                                "focusRequestResult" to if (injectionOnly) null else acquire(),
                                "injectionOnly" to injectionOnly,
                                "elapsedRealtimeMs" to SystemClock.elapsedRealtime(),
                                "model" to Build.MODEL,
                                "sdk" to Build.VERSION.SDK_INT,
                                "os" to Build.VERSION.RELEASE
                            ))
                        }
                        "injectFocus" -> {
                            check(capturing && injectionOnly) { "Focus injection requires an injection-only capture" }
                            val change = ((call.arguments as? Map<*, *>)?.get("change") as? Number)?.toInt()
                            require(change in listOf(-2, -1, 1)) { "Unsupported injected focus change" }
                            // 与真实回调共用记录入口，明确标注来源；不申请或争用系统焦点。
                            record(change!!, "injected")
                            result.success(null)
                        }
                        "events" -> result.success(events.toList())
                        "requestFocus" -> {
                            check(capturing) { "beginCapture must precede requestFocus" }
                            result.success(mapOf(
                                "focusRequestResult" to if (injectionOnly) 1 else acquire(),
                                "source" to if (injectionOnly) "injected" else "system",
                                "elapsedRealtimeMs" to SystemClock.elapsedRealtime()
                            ))
                        }
                        "endCapture" -> {
                            capturing = false
                            if (!injectionOnly) abandon()
                            injectionOnly = false
                            if (!previousKeepScreenOn) {
                                (context as? Activity)?.window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            }
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    result.error("audioFocus", error.toString(), null)
                }
            }
    }
}
