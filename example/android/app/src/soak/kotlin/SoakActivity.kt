package dev.streamaudio.stream_audio_example

import android.os.Debug
import android.os.Process
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class SoakActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.streamaudio/example-reliability")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "preparePerformance" -> {
                        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        result.success(getExternalFilesDir(null)?.absolutePath)
                    }
                    "resources" -> result.success(mapOf(
                        "processCpuUs" to Process.getElapsedCpuTime() * 1000L,
                        "pssBytes" to Debug.getPss() * 1024L
                    ))
                    "finishPerformance" -> {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
