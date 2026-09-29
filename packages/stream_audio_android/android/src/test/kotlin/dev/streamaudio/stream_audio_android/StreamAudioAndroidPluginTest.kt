package dev.streamaudio.stream_audio_android

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Test
import org.mockito.Mockito.*

class StreamAudioAndroidPluginTest {
    @Test
    fun detachUnregistersEveryLivePlayerAndRejectsFurtherCreation() {
        val messenger = mock(BinaryMessenger::class.java)
        val binding = mock(FlutterPlugin.FlutterPluginBinding::class.java)
        `when`(binding.binaryMessenger).thenReturn(messenger)
        val plugin = StreamAudioAndroidPlugin()
        plugin.onAttachedToEngine(binding)
        val first = mock(MethodChannel.Result::class.java)
        val second = mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("create", mapOf("protocol" to 1)), first)
        plugin.onMethodCall(MethodCall("create", mapOf("protocol" to 1)), second)
        verify(first).success(1L)
        verify(second).success(2L)
        clearInvocations(messenger)
        plugin.onDetachedFromEngine(binding)
        verify(messenger).setMessageHandler("dev.streamaudio/control", null)
        verify(messenger).setMessageHandler("dev.streamaudio/events/1", null)
        verify(messenger).setMessageHandler("dev.streamaudio/events/2", null)
        val result = mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("create", mapOf("protocol" to 1)), result)
        verify(result).error("protocol", "Unsupported protocol or detached engine", null)
    }

    @Test
    fun disposeOnlyReleasesTheSelectedPlayerAndIsIdempotent() {
        val messenger = mock(BinaryMessenger::class.java)
        val binding = mock(FlutterPlugin.FlutterPluginBinding::class.java)
        `when`(binding.binaryMessenger).thenReturn(messenger)
        val plugin = StreamAudioAndroidPlugin()
        plugin.onAttachedToEngine(binding)
        repeat(2) { plugin.onMethodCall(MethodCall("create", mapOf("protocol" to 1)), mock(MethodChannel.Result::class.java)) }
        clearInvocations(messenger)
        repeat(2) { plugin.onMethodCall(MethodCall("dispose", mapOf("playerId" to 1)), mock(MethodChannel.Result::class.java)) }
        verify(messenger, times(1)).setMessageHandler("dev.streamaudio/events/1", null)
        verify(messenger, never()).setMessageHandler("dev.streamaudio/events/2", null)
        val result = mock(MethodChannel.Result::class.java)
        plugin.onMethodCall(MethodCall("open", mapOf("playerId" to 2)), result)
        verify(result).error("unsupportedFormat", "M1 provides lifecycle only; PCM arrives in M2", null)
        plugin.onDetachedFromEngine(binding)
    }
}
