package dev.streamaudio.stream_audio_example

import android.content.pm.ApplicationInfo
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0) {
            Class.forName("dev.streamaudio.stream_audio_example.ReliabilityHarness")
                .getMethod("install", FlutterEngine::class.java, android.content.Context::class.java)
                .invoke(null, flutterEngine, this)
            Class.forName("dev.streamaudio.stream_audio_example.InterruptionHarness")
                .getMethod("install", FlutterEngine::class.java, android.content.Context::class.java)
                .invoke(null, flutterEngine, this)
        }
    }
}
