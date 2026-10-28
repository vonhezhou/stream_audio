import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_example/fixtures/pcm_tone.dart';

// 两层共用真实播放器场景，区别仅在事件来源与验收范围。
void runIosInterruptionTests({
  required bool real,
  bool autoRecover = const bool.fromEnvironment('M9_AUTO_RECOVER'),
}) {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('dev.streamaudio/example-notifications');
  const automated = bool.fromEnvironment('M9_AUTOMATED');
  const simulator = bool.fromEnvironment('M9_SIMULATOR');
  if (automated && !real) {
    throw ArgumentError('M9_AUTOMATED requires M9_REAL=true');
  }
  if (autoRecover && !real) {
    throw ArgumentError('M9_AUTO_RECOVER requires M9_REAL=true');
  }
  final mode = automated
      ? (simulator ? 'simulator-competition' : 'system-competition')
      : (real ? 'real' : 'injected');
  const selected = String.fromEnvironment('M9_PHASE', defaultValue: 'playing');
  const phases = ['playing', 'paused', 'buffering', 'draining'];
  if (!phases.contains(selected)) throw ArgumentError('Invalid M9_PHASE');
  final layer = real ? 'system-integration' : 'handling-contract';
  final reports = <Map<String, Object?>>[];
  binding.reportData = {'layer': layer, 'mode': mode, 'cases': reports};

  for (final phase in real ? [selected] : phases) {
    for (final options in real ? [0] : [0, 1]) {
      testWidgets(
        'iOS interruption $phase ${real ? mode : "options=$options"}',
        (tester) async {
          final report = <String, Object?>{
            'layer': layer,
            'endOptions': real ? null : options,
            'phase': phase,
            'mode': mode,
            'platform': 'ios',
            'automaticRecovery': automated || autoRecover,
          };
          reports.add(report);
          StreamAudioPlayer? player;
          StreamSubscription<AudioSnapshot>? subscription;
          Future<void>? writer;
          var stopWriter = false;
          var capturing = false;
          Object? failure;
          StackTrace? failureStack;
          var terminalCount = 0;
          var writing = false;
          var acceptedWrites = 0;
          final states = <String>[];
          final devicePointerEventsBefore =
              binding.shouldPropagateDevicePointerEvents;
          Future<void> waitFor(
            bool Function() condition,
            String reason, {
            int seconds = 10,
          }) async {
            final deadline = DateTime.now().add(Duration(seconds: seconds));
            while (!condition()) {
              if (DateTime.now().isAfter(deadline)) fail('Timed out: $reason');
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
          }

          Future<List<dynamic>> events() async =>
              await native.invokeMethod<List<dynamic>>('interruptionEvents') ??
              [];
          Future<void> screen(String message, {VoidCallback? recover}) async {
            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(
                  body: SafeArea(
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            'M9 · $phase\n$message',
                            textAlign: TextAlign.center,
                          ),
                          if (recover != null)
                            FilledButton(
                              onPressed: recover,
                              child: const Text('恢复会话并播放新测试音'),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
          }

          try {
            // 测试绑定默认丢弃物理触摸；手工真机验收需要接收用户的恢复点击。
            if (real && !automated && !autoRecover) {
              binding.shouldPropagateDevicePointerEvents = true;
            }
            report['device'] = await native.invokeMethod<Object>(
              'beginInterruptionCapture',
            );
            capturing = true;
            await native.invokeMethod<void>('activateInterruptionSession');
            player = await StreamAudioPlayer.create();
            final stream = await player.start(
              AudioStreamConfig(
                input: PcmInput(sampleRate: 24000, channels: 1),
                startPaused: phase == 'paused' || phase == 'draining',
                buffers: AudioBufferLimits(
                  maxWriteBytes: phase == 'draining' ? 960000 : 48000,
                  inputCapacityBytes: phase == 'draining'
                      ? (real && !automated ? 2880000 : 960000)
                      : 48000,
                ),
              ),
            );
            subscription = stream.snapshots.listen((snapshot) {
              if (snapshot.state == AudioState.failed &&
                  !report.containsKey('preInterruptionState')) {
                report['preInterruptionState'] = states.isEmpty
                    ? null
                    : states.last;
              }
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
              // 先实际起播再断供，确保覆盖欠载而非初始缓冲。
              await stream.write(pcmTone(frames: 4800));
              await waitFor(
                () =>
                    stream.snapshot.position > Duration.zero &&
                    stream.snapshot.state == AudioState.buffering,
                'underrun',
              );
            } else {
              // 手工触发需留出操作时间；每批仍小于1MiB，EOF后才进入排空。
              final chunks = real && !automated ? 3 : 1;
              report['drainDurationSeconds'] = real ? chunks * 20 : 2;
              for (var chunk = 0; chunk < chunks; chunk++) {
                await stream.write(pcmTone(frames: real ? 480000 : 48000));
              }
              await stream.endInput();
              await stream.resume();
            }
            await waitFor(
              () => stream.snapshot.state.name == phase,
              'target phase',
            );
            if (phase == 'paused') {
              await waitFor(
                () => acceptedWrites >= 1 && writing,
                'pending write',
              );
              final before = acceptedWrites;
              await Future<void>.delayed(const Duration(milliseconds: 200));
              expect(
                acceptedWrites,
                before,
                reason: 'Paused writer must be blocked',
              );
              expect(writing, true);
            }
            report['readyState'] = stream.snapshot.state.name;
            await screen(
              automated
                  ? '等待辅助 App 触发会话中断，随后自动验证恢复。'
                  : real
                  ? '现在触发一次 Siri 中断，然后结束并返回应用。\n${autoRecover ? "收到中断结束后自动验证恢复。\n" : ""}排空场景请在 60 秒内触发。'
                  : '通知注入回归',
            );
            report['readyUptimeMs'] = await native.invokeMethod<int>(
              'interruptionClock',
            );
            debugPrint(
              'M9_READY ${jsonEncode({'platform': 'ios', 'layer': layer, 'phase': phase, 'mode': mode, 'uptimeMs': report['readyUptimeMs']})}',
            );
            if (!real) await native.invokeMethod<void>('interruptionBegan');
            final end = await stream.done.timeout(
              Duration(seconds: automated ? 60 : (real ? 180 : 5)),
            );
            stopWriter = true;
            await writer?.timeout(const Duration(seconds: 5));
            report['outcome'] = end.outcome.name;
            report['error'] = end.error?.code;
            expect(end.outcome, AudioOutcome.failed);
            expect(end.error?.code, 'audioInterrupted');
            expect(stream.snapshot.buffered, Duration.zero);
            if (phase == 'paused') {
              expect(
                report['writeError'],
                anyOf('audioInterrupted', 'cancelled'),
              );
            }
            if (!real) {
              await native.invokeMethod<void>('interruptionBegan');
              await native.invokeMethod<void>('interruptionEnded', {
                'options': options,
              });
            }
            final deadline = DateTime.now().add(
              Duration(seconds: automated ? 60 : (real ? 180 : 5)),
            );
            List<dynamic> journal;
            do {
              journal = await events();
              if (journal.any((dynamic e) => (e as Map)['type'] == 0)) break;
              if (DateTime.now().isAfter(deadline)) {
                fail(
                  'No interruption-ended notification; preserve as uncovered',
                );
              }
              await Future<void>.delayed(const Duration(milliseconds: 100));
            } while (true);
            expect((journal.first as Map)['type'], 1);
            expect(
              journal.every((dynamic e) => (e as Map)['injected'] == !real),
              true,
            );
            if (automated) {
              expect(
                journal.any((dynamic e) => (e as Map)['wasSuspended'] == true),
                false,
                reason:
                    'App suspension cannot substitute for audio competition',
              );
              expect(
                (journal.first as Map)['uptimeMs'],
                greaterThanOrEqualTo(report['readyUptimeMs'] as int),
              );
            }
            report['nativeEvents'] = journal;
            final position = stream.snapshot.position;
            await Future<void>.delayed(const Duration(milliseconds: 200));
            expect(stream.snapshot.position, position);
            expect(terminalCount, 1);
            expect(
              report['preInterruptionState'],
              phase,
              reason: 'Interruption must occur in the requested playback phase',
            );
            if (real && !automated && !autoRecover) {
              var recover = false;
              await screen(
                '已记录中断开始和结束。点击按钮验证恢复。',
                recover: () => recover = true,
              );
              final recoveryDeadline = DateTime.now().add(
                const Duration(minutes: 3),
              );
              while (!recover) {
                if (DateTime.now().isAfter(recoveryDeadline)) {
                  fail('Recovery not requested');
                }
                await tester.pump(const Duration(milliseconds: 100));
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
              report['userRecoveryRequested'] = true;
              debugPrint('M9_USER_RECOVERY $phase');
              await screen('正在恢复会话并播放新测试音。');
            } else if (real && autoRecover) {
              await screen('已记录中断开始和结束，正在自动恢复会话并播放新测试音。');
            }
            // shouldResume 缺失时，宿主仍可根据用户意图显式恢复会话。
            await native.invokeMethod<void>('activateInterruptionSession');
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
            expect(
              terminalCount,
              1,
              reason: 'Old stream remains terminal after restart',
            );
            report['recoveryPositionUs'] =
                next.snapshot.position.inMicroseconds;
            report['passed'] = true;
            await screen('通过：中断终止一次，等待写入解除，新流播放完成。');
          } catch (error, stack) {
            failure = error;
            failureStack = stack;
          } finally {
            binding.shouldPropagateDevicePointerEvents =
                devicePointerEventsBefore;
            stopWriter = true;
            // 任一步失败仍继续收尾，避免遗留观察者、活动会话或等待写入。
            for (final cleanup in <Future<void> Function()>[
              () async => player?.dispose(),
              () async => writer?.timeout(const Duration(seconds: 5)),
              () async => subscription?.cancel(),
              () async {
                if (capturing) report['nativeEvents'] = await events();
              },
              () async {
                if (capturing) {
                  await native.invokeMethod<void>('endInterruptionCapture');
                }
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
            report['terminalCount'] = terminalCount;
            report['passed'] = report['passed'] == true && failure == null;
            if (failure != null) report['failure'] = failure.toString();
            debugPrint('M9_RESULT ${jsonEncode(report)}');
          }
          if (failure != null) {
            Error.throwWithStackTrace(failure, failureStack!);
          }
        },
        skip: !Platform.isIOS,
        timeout: const Timeout(Duration(minutes: 10)),
      );
    }
  }
}
