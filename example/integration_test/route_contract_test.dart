import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

// 只注入原生事件，播放、背压和清理走实际插件。物理切换另行验收。
Future<void> injectRouteChange() {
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
  if (Platform.isAndroid) {
    for (final loss in [false, true]) {
      testWidgets('Android frozen reply with route loss=$loss', (_) async {
        const control = MethodChannel('dev.streamaudio/example-reliability');
        final player = await StreamAudioPlayer.create();
        addTearDown(player.dispose);
        final stream = await player.start(
          AudioStreamConfig(
            input: PcmInput(sampleRate: 24000, channels: 1),
            startPaused: true,
          ),
        );
        await stream.write(Uint8List(4800));
        final cursor = control.invokeMethod<int>(
          'probeRouteBaseline',
          loss ? 'lateFreezeLoss' : 'stableFreeze',
        );
        if (loss) {
          await expectLater(
            cursor.timeout(timeout),
            throwsA(
              isA<PlatformException>().having(
                (e) => e.code,
                'code',
                'routeChanged',
              ),
            ),
          );
          expect(
            (await stream.done.timeout(timeout)).error?.code,
            'routeChanged',
          );
          expect(stream.snapshot.buffered, Duration.zero);
        } else {
          expect(await cursor.timeout(timeout), 0);
        }
      });
    }
    testWidgets(
      'Android establishes route without an initial routing callback',
      (_) async {
        const channel = MethodChannel('dev.streamaudio/example-reliability');
        final player = await StreamAudioPlayer.create();
        addTearDown(player.dispose);
        final stream = await player.start(
          AudioStreamConfig(
            input: PcmInput(sampleRate: 24000, channels: 1),
            startPaused: true,
          ),
        );
        // 只移除测试轨道的系统通知，播放与设备查询仍使用真实 AudioTrack。
        await channel.invokeMethod<void>('probeRouteBaseline', 'detach');
        await stream.write(Uint8List(48000));
        await stream.resume();
        await stream.snapshots
            .firstWhere((s) => s.position > Duration.zero)
            .timeout(timeout);
        final route = await channel.invokeMapMethod<String, int?>(
          'probeRouteBaseline',
          'inspect',
        );
        expect(route!['actual'], isNotNull);
        expect(route['baseline'], route['actual']);
        await stream.pause();
        await channel.invokeMethod<void>('probeRouteBaseline', 'replace');
        await stream.resume();
        final result = await stream.done.timeout(timeout);
        expect(result.error?.code, 'routeChanged');
        expect(stream.snapshot.buffered, Duration.zero);
      },
    );
    const channel = MethodChannel('dev.streamaudio/example-reliability');
    testWidgets(
      'Android releases a blocked write before EOF when AudioTrack stalls',
      (_) async {
        final player = await StreamAudioPlayer.create();
        addTearDown(player.dispose);
        final config = AudioStreamConfig(
          input: PcmInput(sampleRate: 24000, channels: 1),
          buffers: AudioBufferLimits(
            maxWriteBytes: 48000,
            inputCapacityBytes: 48000,
          ),
        );
        final stream = await player.start(config);
        final progress = stream.snapshots.firstWhere(
          (s) => s.position > Duration.zero,
        );
        await stream.write(Uint8List(48000));
        await progress.timeout(timeout);
        await channel.invokeMethod<void>('probeRouteBaseline', 'stallTrack');
        final blocked = expectLater(
          stream.write(Uint8List(48000)),
          throwsA(
            isA<AudioException>().having(
              (e) => e.code,
              'code',
              anyOf('outputStalled', 'cancelled'),
            ),
          ),
        );
        final result = await stream.done.timeout(const Duration(seconds: 13));
        expect(result.error?.code, 'outputStalled');
        expect(stream.snapshot.buffered, Duration.zero);
        await blocked.timeout(timeout);
        final next = await player.start(config);
        await next.write(Uint8List(14400));
        await next.endInput();
        expect(
          (await next.done.timeout(timeout)).outcome,
          AudioOutcome.completed,
        );
        expect(next.snapshot.position, const Duration(milliseconds: 300));
      },
    );
    for (final slots in [2, 3]) {
      testWidgets(
        'Android checks the route before shared boundary progress ($slots slots)',
        (_) async {
          final sequence = await AudioSequence.create(
            prefetchThirdPcm: slots == 3,
          );
          addTearDown(sequence.dispose);
          final input = PcmInput(sampleRate: 24000, channels: 1);
          await sequence.pause();
          final items = <SequenceStream>[];
          for (var index = 0; index < slots; index++) {
            final stream = await sequence.openStream(input).timeout(timeout);
            await stream.write(
              Uint8List(index == 0 ? 36000 : 12000 ~/ (slots - 1)),
            );
            await stream.endInput();
            items.add(stream);
          }
          final started = items.first.snapshots.firstWhere(
            (s) => s.position > Duration.zero,
          );
          await sequence.resume();
          await started.timeout(timeout);
          await channel.invokeMethod<void>(
            'probeRouteBaseline',
            'stalePlaying',
          );
          for (final item in items) {
            expect(
              (await item.done.timeout(timeout)).error?.code,
              'routeChanged',
            );
          }
        },
      );
    }
    testWidgets('Android checks the route before explicit pause', (_) async {
      final player = await StreamAudioPlayer.create();
      addTearDown(player.dispose);
      final config = AudioStreamConfig(
        input: PcmInput(sampleRate: 24000, channels: 1),
      );
      final stream = await player.start(config);
      final started = stream.snapshots.firstWhere(
        (s) => s.position > Duration.zero,
      );
      await stream.write(Uint8List(36000));
      await started.timeout(timeout);
      await channel.invokeMethod<void>('probeRouteBaseline', 'stalePlaying');
      await expectLater(
        stream.pause(),
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'routeChanged'),
        ),
      );
      expect((await stream.done.timeout(timeout)).error?.code, 'routeChanged');
      expect(stream.snapshot.buffered, Duration.zero);
      final fresh = await player.start(config);
      await fresh.write(Uint8List(14400));
      await fresh.endInput();
      expect(
        (await fresh.done.timeout(timeout)).outcome,
        AudioOutcome.completed,
      );
    });
    for (final (changed, split) in [
      (true, false),
      (true, true),
      (false, true),
    ]) {
      testWidgets(
        'Android late EOF after starvation, changed=$changed split=$split',
        (_) async {
          final player = await StreamAudioPlayer.create();
          addTearDown(player.dispose);
          final stream = await player.start(
            AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
          );
          final started = stream.snapshots.firstWhere(
            (s) => s.position > Duration.zero,
          );
          await stream.write(Uint8List(split ? 36001 : 36000));
          await started.timeout(timeout);
          // 直到轨道已经耗尽才封口，避免走提前收到 EOF 的排空分支。
          final depleted = stream.snapshots.firstWhere(
            (s) =>
                s.state == AudioState.failed ||
                (s.state == AudioState.buffering && s.position > Duration.zero),
          );
          if (changed) {
            await channel.invokeMethod<void>(
              'probeRouteBaseline',
              'stalePlaying',
            );
          }
          final last = await depleted.timeout(timeout);
          if (last.state == AudioState.buffering) {
            // 保留半帧时只补齐后续 100 ms，不重交前一个字节。
            if (split) await stream.write(Uint8List(4799));
            await stream.endInput();
          }
          final result = await stream.done.timeout(timeout);
          if (changed) {
            expect(result.error?.code, 'routeChanged');
            expect(last.state, AudioState.failed);
            expect(last.position, lessThan(const Duration(milliseconds: 750)));
          } else {
            expect(result.outcome, AudioOutcome.completed);
            expect(last.position, const Duration(milliseconds: 750));
            expect(stream.snapshot.position, const Duration(milliseconds: 850));
          }
        },
      );
    }
    testWidgets('Android checks the route before direct drain completion', (
      _,
    ) async {
      final player = await StreamAudioPlayer.create();
      addTearDown(player.dispose);
      final stream = await player.start(
        AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
      );
      final started = stream.snapshots.firstWhere(
        (s) => s.position > Duration.zero,
      );
      await stream.write(Uint8List(36000));
      await started.timeout(timeout);
      await channel.invokeMethod<void>('probeRouteBaseline', 'stalePlaying');
      await stream.endInput();
      expect((await stream.done.timeout(timeout)).error?.code, 'routeChanged');
    });
  }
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
      final beforeLoss = stream.snapshot.position;
      await injectRouteChange().timeout(timeout);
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
      expect(oldPosition, greaterThanOrEqualTo(beforeLoss));
      if (phase == AudioState.paused) expect(oldPosition, Duration.zero);
      if (phase == AudioState.buffering) {
        expect(oldPosition, const Duration(milliseconds: 200));
      }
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
