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
        var previousKeepScreenOn = false
        val listener = AudioManager.OnAudioFocusChangeListener { change ->
            if (capturing) {
                if (events.size == 128) events.removeAt(0)
                events.add(mapOf(
                    "focusChange" to change,
                    "elapsedRealtimeMs" to SystemClock.elapsedRealtime(),
                    "source" to "system"
                ))
            }
        }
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
                            if (capturing) abandon()
                            events.clear()
                            if (!capturing) {
                                val flags = (context as? Activity)?.window?.attributes?.flags ?: 0
                                previousKeepScreenOn = flags and WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON != 0
                            }
                            capturing = true
                            (context as? Activity)?.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                            result.success(mapOf(
                                "focusRequestResult" to acquire(),
                                "elapsedRealtimeMs" to SystemClock.elapsedRealtime(),
                                "model" to Build.MODEL,
                                "sdk" to Build.VERSION.SDK_INT,
                                "os" to Build.VERSION.RELEASE
                            ))
                        }
                        "events" -> result.success(events.toList())
                        "requestFocus" -> {
                            check(capturing) { "beginCapture must precede requestFocus" }
                            result.success(mapOf(
                                "focusRequestResult" to acquire(),
                                "elapsedRealtimeMs" to SystemClock.elapsedRealtime()
                            ))
                        }
                        "endCapture" -> {
                            capturing = false
                            abandon()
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
