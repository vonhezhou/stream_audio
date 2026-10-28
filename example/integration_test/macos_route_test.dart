import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_example/fixtures/pcm_tone.dart';

// 每轮仅验证一种状态；看到 READY 后再手工切换真实输出设备。
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('dev.streamaudio/example-route');
  const phase = String.fromEnvironment('M10_PHASE', defaultValue: 'playing');
  const transition = String.fromEnvironment('M10_TRANSITION');
  if (!['playing', 'paused', 'buffering', 'draining'].contains(phase)) {
    throw ArgumentError('Invalid M10_PHASE');
  }
  if (transition.isEmpty) {
    throw ArgumentError(
      'M10_TRANSITION must describe the physical route change',
    );
  }
  final report = <String, Object?>{
    'platform': Platform.operatingSystem,
    'mode': 'physical-output-switch',
    'phase': phase,
    'transition': transition,
    'passed': false,
  };
  binding.reportData = report;
  testWidgets(
    'macOS output switch while $phase',
    (tester) async {
      StreamAudioPlayer? player;
      StreamSubscription<AudioSnapshot>? subscription;
      Future<void>? writer;
      var stopWriter = false;
      var capturing = false;
      var acceptedWrites = 0;
      var writing = false;
      var terminals = 0;
      Object? failure;
      StackTrace? failureStack;
      final states = <String>[];
      Future<void> waitFor(bool Function() condition, String reason) async {
        final deadline = DateTime.now().add(const Duration(seconds: 10));
        while (!condition()) {
          if (DateTime.now().isAfter(deadline)) fail('Timed out: $reason');
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }

      Future<void> screen(String text) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: Text('M10 · $phase\n$text', textAlign: TextAlign.center),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      try {
        player = await StreamAudioPlayer.create();
        final stream = await player.start(
          AudioStreamConfig(
            input: PcmInput(sampleRate: 24000, channels: 1),
            startPaused: phase == 'paused' || phase == 'draining',
            buffers: AudioBufferLimits(
              maxWriteBytes: phase == 'draining' ? 960000 : 48000,
              inputCapacityBytes: phase == 'draining' ? 2880000 : 48000,
            ),
          ),
        );
        subscription = stream.snapshots.listen((snapshot) {
          if (snapshot.state == AudioState.failed) {
            report['preFailureState'] = states.isEmpty ? null : states.last;
          }
          if (states.isEmpty || states.last != snapshot.state.name) {
            states.add(snapshot.state.name);
          }
          if ([
            AudioState.failed,
            AudioState.completed,
            AudioState.stopped,
          ].contains(snapshot.state)) {
            terminals++;
          }
        });
        if (phase == 'playing' || phase == 'paused') {
          final chunk = pcmTone(frames: 24000);
          writer = () async {
            try {
              while (!stopWriter) {
                writing = true;
                await stream.write(chunk);
                writing = false;
                acceptedWrites++;
              }
            } on AudioException catch (error) {
              report['writeError'] = error.code;
            } finally {
              writing = false;
            }
          }();
        } else if (phase == 'buffering') {
          await stream.write(pcmTone(frames: 4800));
          await waitFor(
            () =>
                stream.snapshot.position > Duration.zero &&
                stream.snapshot.state == AudioState.buffering,
            'underrun after playback',
          );
        } else {
          // 有界预供60秒，给手工切换留出窗口；每批小于1MiB。
          for (var i = 0; i < 3; i++) {
            await stream.write(pcmTone(frames: 480000));
          }
          await stream.endInput();
          await stream.resume();
        }
        await waitFor(
          () => stream.snapshot.state.name == phase,
          'target phase',
        );
        if (phase == 'paused') {
          await waitFor(() => acceptedWrites >= 1 && writing, 'pending write');
          final before = acceptedWrites;
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(
            acceptedWrites,
            before,
            reason: 'Paused writer must be blocked',
          );
          expect(writing, true);
        }
        // 起播可能产生配置通知，只将 READY 后的物理切换计入验收。
        report['device'] = await native.invokeMethod<Object>('begin');
        capturing = true;
        report['readyState'] = stream.snapshot.state.name;
        report['readyUptimeMs'] = await native.invokeMethod<int>('clock');
        await screen('现在切换输出：$transition\n排空场景请在60秒内完成。');
        debugPrint('M10_READY ${jsonEncode(report)}');
        final result = await stream.done.timeout(const Duration(seconds: 90));
        stopWriter = true;
        await writer?.timeout(const Duration(seconds: 5));
        report['outcome'] = result.outcome.name;
        report['error'] = result.error?.code;
        expect(result.outcome, AudioOutcome.failed);
        expect(result.error?.code, 'routeChanged');
        expect(report['preFailureState'], phase);
        expect(stream.snapshot.buffered, Duration.zero);
        if (phase == 'paused') {
          expect(report['writeError'], anyOf('routeChanged', 'cancelled'));
        }
        List<dynamic> journal = [];
        final routeDeadline = DateTime.now().add(const Duration(seconds: 5));
        while (true) {
          journal = await native.invokeMethod<List<dynamic>>('events') ?? [];
          if (journal.any((dynamic entry) {
            final event = entry as Map;
            return event['injected'] == false &&
                (event['uptimeMs'] as int) >=
                    (report['readyUptimeMs'] as int) &&
                (event['previous'] as Map)['deviceId'] !=
                    (event['current'] as Map)['deviceId'];
          })) {
            break;
          }
          if (DateTime.now().isAfter(routeDeadline)) {
            fail('Missing actual CoreAudio output device change');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        report['nativeEvents'] = journal;
        final position = stream.snapshot.position;
        final next = await player.start(
          AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
        );
        await next.write(pcmTone(frames: 7200));
        await next.endInput();
        expect(
          (await next.done.timeout(const Duration(seconds: 5))).outcome,
          AudioOutcome.completed,
        );
        expect(next.snapshot.position, const Duration(milliseconds: 300));
        expect(stream.snapshot.position, position);
        expect(terminals, 1);
        report['recoveryPositionUs'] = next.snapshot.position.inMicroseconds;
        report['passed'] = true;
        await screen('通过：旧流终止一次，新流播放300ms完成。');
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
      } finally {
        stopWriter = true;
        for (final cleanup in <Future<void> Function()>[
          () async => player?.dispose(),
          () async => writer?.timeout(const Duration(seconds: 5)),
          () async => subscription?.cancel(),
          () async {
            if (capturing) {
              report['nativeEvents'] = await native.invokeMethod<List<dynamic>>(
                'events',
              );
            }
          },
          () async {
            if (capturing) await native.invokeMethod<void>('end');
          },
        ]) {
          try {
            await cleanup();
          } catch (error, stack) {
            failure ??= error;
            failureStack ??= stack;
          }
        }
        report['states'] = states;
        report['terminalCount'] = terminals;
        report['passed'] = report['passed'] == true && failure == null;
        if (failure != null) report['failure'] = failure.toString();
        debugPrint('M10_RESULT ${jsonEncode(report)}');
      }
      if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
    },
    skip: !Platform.isMacOS,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
