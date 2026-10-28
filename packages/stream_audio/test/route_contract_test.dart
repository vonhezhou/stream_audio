import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'support/player_test_support.dart';

// 公共层路由失效契约：注入平台事件，不依赖设备切换或原生音频引擎。
void main() {
  late StreamAudioPlatform original;
  late FakePlatform platform;
  late StreamAudioPlayer player;
  late FakeConnection connection;
  setUp(() async {
    original = StreamAudioPlatform.instance;
    platform = FakePlatform();
    StreamAudioPlatform.instance = platform;
    player = await StreamAudioPlayer.create();
    connection = platform.connections.single;
  });
  tearDown(() async {
    await player.dispose();
    StreamAudioPlatform.instance = original;
  });

  for (final phase in [
    AudioState.playing,
    AudioState.paused,
    AudioState.buffering,
    AudioState.draining,
  ]) {
    test(
      'routeChanged during ${phase.name} terminates once and permits reuse',
      () async {
        final stream = await player.start(
          pcm(paused: phase == AudioState.paused),
        );
        final generation = connection.opened.last;
        final states = <AudioState>[];
        final subscription = stream.snapshots.listen(
          (snapshot) => states.add(snapshot.state),
        );
        if (phase == AudioState.draining) await stream.endInput();
        connection.controller.add(
          AudioPlatformEvent(
            generation: generation,
            state: phase,
            position: const Duration(milliseconds: 200),
            buffered: phase == AudioState.buffering
                ? Duration.zero
                : const Duration(seconds: 1),
          ),
        );
        await tick();
        expect(stream.snapshot.state, phase);
        Future<void>? pending;
        if (phase == AudioState.paused) {
          connection.writeGate = Completer<void>();
          pending = expectLater(
            stream.write(Uint8List(4)),
            throwsA(code('routeChanged')),
          );
        }
        void routeChanged() => connection.emit(
          AudioState.failed,
          generation: generation,
          error: const AudioException('routeChanged', 'Default output changed'),
        );
        routeChanged();
        await pending;
        final result = await stream.done;
        expect(result.outcome, AudioOutcome.failed);
        expect(result.error?.code, 'routeChanged');
        expect(stream.snapshot.buffered, Duration.zero);
        final position = stream.snapshot.position;
        routeChanged();
        connection.emit(AudioState.completed, generation: generation);
        await tick();
        expect(
          states.where((state) => state == AudioState.failed),
          hasLength(1),
        );
        expect(states, isNot(contains(AudioState.completed)));

        connection.writeGate?.complete();
        connection.writeGate = null;
        final next = await player.start(pcm());
        routeChanged(); // 已关闭代际的晚到通知不能污染新流。
        connection.emit(AudioState.playing, generation: generation);
        await tick();
        expect(next.snapshot.state, AudioState.buffering);
        await next.write(Uint8List(4));
        await next.endInput();
        connection.controller.add(
          AudioPlatformEvent(
            generation: connection.opened.last,
            state: AudioState.completed,
            position: const Duration(milliseconds: 300),
          ),
        );
        expect((await next.done).outcome, AudioOutcome.completed);
        expect(next.snapshot.position, const Duration(milliseconds: 300));
        expect(stream.snapshot.position, position);
        expect(stream.snapshot.state, AudioState.failed);
        await subscription.cancel();
      },
    );
  }
}
