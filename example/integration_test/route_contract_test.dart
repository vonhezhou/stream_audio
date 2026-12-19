import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

// 只注入原生事件，播放、背压和清理走实际插件。物理切换另行验收。
Future<void> _inject() {
  final channel = switch (Platform.operatingSystem) {
    'ios' => 'example-notifications',
    'android' => 'example-reliability',
    'macos' => 'example-route',
    _ => throw UnsupportedError(Platform.operatingSystem),
  };
  return MethodChannel('dev.streamaudio/$channel')
      .invokeMethod<void>('routeChanged');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const timeout = Duration(seconds: 5);
  for (final phase in [
    AudioState.playing,
    AudioState.paused,
    AudioState.buffering,
    AudioState.draining,
  ]) {
    testWidgets('native route change during ${phase.name}', (_) async {
      final player = await StreamAudioPlayer.create();
      addTearDown(player.dispose);
      final stream = await player.start(
        AudioStreamConfig(
          input: PcmInput(sampleRate: 24000, channels: 1),
          startPaused: phase == AudioState.paused,
          buffers: AudioBufferLimits(
            maxWriteBytes: 48000,
            inputCapacityBytes: 48000,
          ),
        ),
      );
      final states = <AudioState>[];
      final subscription = stream.snapshots.listen((s) => states.add(s.state));
      addTearDown(subscription.cancel);
      await stream
          .write(Uint8List(phase == AudioState.buffering ? 9600 : 48000))
          .timeout(timeout);
      if (phase == AudioState.draining) await stream.endInput();
      // buffering 必须是起播后的断供，排除初始空队列。
      bool ready(AudioSnapshot s) =>
          s.state == phase &&
          (phase == AudioState.buffering
              ? s.position > Duration.zero
              : s.buffered > Duration.zero);
      if (!ready(stream.snapshot)) {
        await stream.snapshots.firstWhere(ready).timeout(timeout);
      }
      Future<String>? pending;
      if (phase == AudioState.paused) {
        var settled = false;
        pending = () async {
          try {
            await stream.write(Uint8List(48000));
            return 'accepted';
          } on AudioException catch (error) {
            return error.code;
          } finally {
            settled = true;
          }
        }();
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(settled, isFalse);
      }
      expect(stream.snapshot.state, phase);
      await _inject().timeout(timeout);
      final result = await stream.done.timeout(timeout);
      expect(result.outcome, AudioOutcome.failed);
      expect(result.error?.code, 'routeChanged');
      expect(stream.snapshot.buffered, Duration.zero);
      if (pending != null) {
        expect(
          await pending.timeout(timeout),
          anyOf('routeChanged', 'cancelled'),
        );
      }
      final oldPosition = stream.snapshot.position;
      // 换采样率和声道，确保新流不沿用旧 PCM 配置。
      final next = await player
          .start(
            AudioStreamConfig(input: PcmInput(sampleRate: 48000, channels: 2)),
          )
          .timeout(timeout);
      await next.write(Uint8List(14400 * 4)).timeout(timeout);
      await next.endInput();
      expect(
        (await next.done.timeout(timeout)).outcome,
        AudioOutcome.completed,
      );
      expect(next.snapshot.position, const Duration(milliseconds: 300));
      expect(stream.snapshot.position, oldPosition);
      expect(
        states.where(
          (s) => [
            AudioState.failed,
            AudioState.completed,
            AudioState.stopped,
          ].contains(s),
        ),
        [AudioState.failed],
      );
    });
  }
}
