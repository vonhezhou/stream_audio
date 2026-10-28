import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_example/fixtures/pcm_tone.dart';

// 注入和系统接入共用宿主处理策略，不替换被测播放器。
void runAndroidInterruptionTests({required bool injected}) {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('dev.streamaudio/example-focus');
  const selectedPhase = String.fromEnvironment(
    'M9_PHASE',
    defaultValue: 'playing',
  );
  const selectedFocus = String.fromEnvironment(
    'M9_FOCUS',
    defaultValue: 'transient',
  );
  if (!['playing', 'paused', 'buffering', 'draining'].contains(selectedPhase)) {
    throw ArgumentError('Invalid M9_PHASE');
  }
  if (!['transient', 'permanent'].contains(selectedFocus)) {
    throw ArgumentError('Invalid M9_FOCUS');
  }
  final layer = injected ? 'handling-contract' : 'system-integration';
  final mode = injected ? 'injected-focus' : 'system-focus';
  final reports = <Map<String, Object?>>[];
  binding.reportData = {'layer': layer, 'mode': mode, 'cases': reports};
  for (final phase
      in injected
          ? ['playing', 'paused', 'buffering', 'draining']
          : [selectedPhase]) {
    for (final focus
        in injected ? ['transient', 'permanent'] : [selectedFocus]) {
      final report = <String, Object?>{
        'platform': 'android',
        'phase': phase,
        'focus': focus,
        'layer': layer,
        'mode': mode,
        'passed': false,
      };
      reports.add(report);

      testWidgets(
        'Android $mode $focus during $phase',
        (tester) async {
          StreamAudioPlayer? player;
          StreamSubscription<AudioSnapshot>? subscription;
          Future<void>? writer;
          var stopWriter = false;
          var writing = false;
          var acceptedWrites = 0;
          var terminalCount = 0;
          var passed = false;
          Object? failure;
          StackTrace? failureStack;
          final states = <String>[];
          Future<void> waitFor(
            bool Function() condition,
            String reason, {
            int seconds = 10,
          }) async {
            final timer = Stopwatch()..start();
            while (!condition()) {
              if (timer.elapsed > Duration(seconds: seconds)) {
                fail('Timed out: $reason');
              }
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
          }

          Future<List<Map<Object?, Object?>>> events() async {
            final values =
                await native.invokeMethod<List<Object?>>('events') ?? [];
            return values
                .map((value) => Map<Object?, Object?>.from(value! as Map))
                .toList();
          }

          Future<Map<Object?, Object?>> waitForFocus(int change) async {
            final timer = Stopwatch()..start();
            while (timer.elapsed < const Duration(seconds: 45)) {
              final journal = await events();
              for (final event in journal) {
                if (event['focusChange'] == change) return event;
              }
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
            fail(
              'No system focus callback $change; helper must own real focus',
            );
          }

          try {
            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(
                  body: Center(
                    child: Text(
                      injected
                          ? 'M9 Android：焦点通知注入回归'
                          : 'M9 Android：等待辅助 App 验证系统焦点接入。',
                    ),
                  ),
                ),
              ),
            );
            final device = await native.invokeMapMethod<String, Object?>(
              'beginCapture',
              {'injected': injected},
            );
            report['device'] = device;
            expect(device?['injectionOnly'], injected);
            if (!injected) {
              expect(
                device?['focusRequestResult'],
                1,
                reason: 'Host must own focus',
              );
            }
            player = await StreamAudioPlayer.create();
            final stream = await player.start(
              AudioStreamConfig(
                input: PcmInput(sampleRate: 24000, channels: 1),
                startPaused: phase == 'paused' || phase == 'draining',
                buffers: AudioBufferLimits(
                  maxWriteBytes: phase == 'draining' ? 960000 : 48000,
                  inputCapacityBytes: phase == 'draining' ? 960000 : 48000,
                ),
              ),
            );
            subscription = stream.snapshots.listen((snapshot) {
              if (states.isEmpty || states.last != snapshot.state.name) {
                states.add(snapshot.state.name);
              }
              if ([
                AudioState.failed,
                AudioState.completed,
                AudioState.stopped,
              ].contains(snapshot.state)) {
                terminalCount++;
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
              // API 31 前无法降低 AudioTrack 启播阈值，预供 1 秒以越过默认输出缓冲。
              await stream.write(pcmTone(frames: 24000));
              await waitFor(
                () =>
                    stream.snapshot.position > Duration.zero &&
                    stream.snapshot.state == AudioState.buffering,
                'underrun after playback',
              );
            } else {
              // 给电脑启动辅助应用留出窗口；恢复后检查 EOF 状态和播放进度。
              await stream.write(pcmTone(frames: 480000));
              await stream.endInput();
              await stream.resume();
            }
            await waitFor(
              () => stream.snapshot.state.name == phase,
              'target phase',
            );
            if (phase == 'paused') {
              await waitFor(
                () => acceptedWrites > 0 && writing,
                'blocked writer',
              );
              final before = acceptedWrites;
              await Future<void>.delayed(const Duration(milliseconds: 200));
              expect(acceptedWrites, before);
            }
            report['readyState'] = stream.snapshot.state.name;
            debugPrint(
              'M9_READY ${jsonEncode({'platform': 'android', 'layer': layer, 'phase': phase, 'focus': focus})}',
            );
            if (injected) {
              await native.invokeMethod<void>('injectFocus', {
                'change': focus == 'transient' ? -2 : -1,
              });
            }
            final loss = await waitForFocus(focus == 'transient' ? -2 : -1);
            report['loss'] = loss;
            // Android external 的处理由宿主负责，插件不伪造 audioInterrupted。
            if (focus == 'transient') {
              // 后台执行若已错过失焦窗口，不能用历史 LOSS/GAIN 冒充期间暂停。
              expect(
                (await events()).any((event) => event['focusChange'] == 1),
                false,
                reason: 'Pause observation must start before focus gain',
              );
              await stream.pause();
              await waitFor(
                () => stream.snapshot.state == AudioState.paused,
                'host paused stream on transient loss',
              );
              if (writer != null) {
                await waitFor(() => writing, 'writer blocked while focus lost');
              }
              // 位置由AudioTrack异步上报；先确认连续暂停快照稳定，再观察失焦窗口。
              final settling = Stopwatch()..start();
              var lastChange = Duration.zero;
              var pausedPosition = stream.snapshot.position;
              var stableSnapshots = 1;
              final pauseSubscription = stream.snapshots.listen((snapshot) {
                if (snapshot.state != AudioState.paused) return;
                if (snapshot.position != pausedPosition) {
                  pausedPosition = snapshot.position;
                  lastChange = settling.elapsed;
                  stableSnapshots = 1;
                } else {
                  stableSnapshots++;
                }
              });
              try {
                await waitFor(
                  () =>
                      stream.snapshot.state == AudioState.paused &&
                      stableSnapshots >= 3 &&
                      settling.elapsed - lastChange >=
                          const Duration(milliseconds: 200),
                  'stable paused position snapshots',
                );
              } finally {
                await pauseSubscription.cancel();
              }
              report['pauseSettledPositionUs'] = pausedPosition.inMicroseconds;
              final pausedWrites = acceptedWrites;
              await Future<void>.delayed(const Duration(milliseconds: 200));
              expect(stream.snapshot.position, pausedPosition);
              expect(acceptedWrites, pausedWrites);
              expect(
                (await events()).any((event) => event['focusChange'] == 1),
                false,
                reason: 'Paused playback and backpressure must be observed while focus is lost',
              );
              report['focusLossWindowVerified'] = true;
              expect(terminalCount, 0);
              if (injected) {
                await native.invokeMethod<void>('injectFocus', {'change': 1});
              }
              final gain = await waitForFocus(1);
              report['gain'] = gain;
              expect(
                gain['elapsedRealtimeMs'] as int,
                greaterThan(loss['elapsedRealtimeMs'] as int),
              );
              if (phase == 'paused') {
                // 用户原本暂停时，焦点恢复不能覆盖用户意图。
                await Future<void>.delayed(const Duration(milliseconds: 200));
                expect(stream.snapshot.state, AudioState.paused);
                expect(stream.snapshot.position, pausedPosition);
                report['userPausePreserved'] = true;
              } else {
                await stream.resume();
                if (phase == 'buffering') {
                  // 欠载后重新起播同样需要越过旧系统的设备阈值。
                  await stream.write(pcmTone(frames: 24000));
                }
                await waitFor(
                  () => stream.snapshot.position > pausedPosition,
                  'old stream advances after focus gain',
                );
                if (phase == 'draining') {
                  expect(stream.snapshot.inputClosed, true);
                  expect(stream.snapshot.state, AudioState.draining);
                }
                report['resumedPositionUs'] =
                    stream.snapshot.position.inMicroseconds;
              }
            }
            // 永久失焦立即终止旧流；临时失焦验证恢复后再显式结束本轮测试音。
            stopWriter = true;
            await stream.stop();
            await writer?.timeout(const Duration(seconds: 5));
            final end = await stream.done.timeout(const Duration(seconds: 5));
            expect(end.outcome, AudioOutcome.stopped);
            expect(stream.snapshot.buffered, Duration.zero);
            await Future<void>.delayed(const Duration(milliseconds: 150));
            expect(terminalCount, 1);
            if (phase == 'paused' || focus == 'permanent' && writer != null) {
              expect(report['writeError'], anyOf('cancelled', 'inputClosed'));
            }
            report['oldOutcome'] = end.outcome.name;
            final oldPosition = stream.snapshot.position;
            // 注入不启动辅助App；回到前台才能重新申请焦点属于真实系统接入验证。
            if (!injected) {
              await waitFor(
                () => binding.lifecycleState == AppLifecycleState.resumed,
                'host returns to foreground',
                seconds: 30,
              );
            }
            if (focus == 'permanent') {
              report['explicitRecovery'] = await native
                  .invokeMapMethod<String, Object?>('requestFocus');
              expect(
                (report['explicitRecovery']! as Map)['focusRequestResult'],
                1,
              );
            }
            final next = await player.start(
              AudioStreamConfig(
                input: PcmInput(sampleRate: 24000, channels: 1),
              ),
            );
            await next.write(pcmTone(frames: 7200));
            await next.endInput();
            expect(
              (await next.done.timeout(const Duration(seconds: 5))).outcome,
              AudioOutcome.completed,
            );
            expect(next.snapshot.position, const Duration(milliseconds: 300));
            expect(terminalCount, 1);
            expect(stream.snapshot.position, oldPosition);
            report['recoveryPositionUs'] =
                next.snapshot.position.inMicroseconds;
            passed = true;
          } catch (error, stack) {
            failure = error;
            failureStack = stack;
          } finally {
            stopWriter = true;
            // 任一步骤失败仍继续释放订阅和宿主焦点，保留首个失败供测试上报。
            Future<void> cleanup(Future<void> Function() action) async {
              try {
                await action();
              } catch (error, stack) {
                passed = false;
                failure ??= error;
                failureStack ??= stack;
              }
            }

            await cleanup(() async {
              await player?.dispose();
            });
            await cleanup(() async {
              await writer?.timeout(const Duration(seconds: 5));
            });
            await cleanup(() async {
              await subscription?.cancel();
            });
            await cleanup(() async {
              final journal = await events();
              report['nativeEvents'] = journal;
              expect(journal, isNotEmpty);
              expect(
                journal.every(
                  (event) =>
                      event['source'] == (injected ? 'injected' : 'system'),
                ),
                true,
              );
            });
            await cleanup(() async {
              await native.invokeMethod<void>('endCapture');
            });
            report['passed'] = passed;
            report['states'] = states;
            report['terminalCount'] = terminalCount;
            if (failure != null) report['failure'] = failure.toString();
            debugPrint('M9_RESULT ${jsonEncode(report)}');
          }
          if (failure != null) {
            Error.throwWithStackTrace(failure!, failureStack!);
          }
        },
        skip: !Platform.isAndroid,
        timeout: const Timeout(Duration(minutes: 3)),
      );
    }
  }
}
