import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder, Endian, Int16List;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_linux/stream_audio_linux.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../integration_test/decoded_sequence_test.dart' as decoded_sequence;
import '../integration_test/decoded_wave_probe.dart' as decoded;
import '../integration_test/desktop_wave_test.dart'
    show DesktopWaveBackend, desktopWaveTests;
import '../integration_test/pcm_sequence_test.dart' as sequence;
import '../integration_test/sequence_wave_test.dart' as pcm;
import '../integration_test/support/desktop_wave.dart' show DesktopWave;
import '../integration_test/support/sequence_probe.dart';
import 'desktop_sequence_soak_test.dart' show desktopSoak;

// 只在 linux_wave.py 创建的私有 PulseAudio 服务下运行。
void main() {
  final env = Platform.environment;
  if (env['PULSE_SINK'] != 'sequence' ||
      env['PULSE_SERVER'] != 'unix:${env['PULSE_RUNTIME_PATH']}/native') {
    throw StateError('Expected private PulseAudio service');
  }
  if (Platform.isMacOS) StreamAudioLinux.registerWith();
  if (StreamAudioPlatform.instance is! StreamAudioLinux) {
    throw StateError('Linux audio plugin not registered');
  }
  if (const bool.fromEnvironment('PULSE_SOAK')) {
    desktopSoak(pulse: true);
  } else if (const bool.fromEnvironment('PULSE_FREEZE')) {
    if (env['PULSE_FREEZE_THREE'] == '1') {
      _freezeThree();
    } else {
      _freezeWave();
    }
  } else if (const bool.fromEnvironment('PULSE_SUITE')) {
    IntegrationTestWidgetsFlutterBinding.ensureInitialized();
    group('PCM sequence', sequence.main);
    if (Platform.isLinux) group('Decoded sequence', decoded_sequence.main);
    group('PulseAudio output', () => desktopWaveTests(pulse: true));
    _beforeFirstFrame();
    _stalledOgg(changeRoute: false);
    _stalledOgg(changeRoute: true);
    // 先只迁移播放流，保持默认输出不变，单独覆盖流移动回调。
    for (final (origin, target, move, sameFormat) in [
      for (final move in [true, false]) ...[
        ('sequence', 'replacement', move, false),
        ('sequence', 'mono', move, false),
      ],
      // 保持源格式不变，确认新输出根据新端点重新选择客户端转换。
      ('sequence', 'replacement', false, true),
      ('replacement', 'sequence', false, true),
    ]) {
      const specs = {
        'sequence': 's16le 2ch 48000Hz',
        'replacement': 's16le 2ch 44100Hz',
        'mono': 's16le 1ch 48000Hz',
      };
      final action = move ? 'active stream move' : 'paused default sink change';
      final suffix = sameFormat ? ' with same-format recovery' : '';
      testWidgets(
        'real $action to ${specs[target]} during two Ogg decoders$suffix',
        (_) async {
          final reset = await Process.run('pactl', [
            'set-default-sink',
            origin,
          ]);
          expect(reset.exitCode, 0, reason: reset.stderr.toString());
          final probe = SequenceProbe(StreamAudioPlatform.instance);
          StreamAudioPlatform.instance = probe;
          addTearDown(() => StreamAudioPlatform.instance = probe.backend);
          final player = await AudioSequence.create(
            buffers: move
                ? AudioBufferLimits(
                    decodedCapacity: const Duration(milliseconds: 1200),
                  )
                : null,
          );
          addTearDown(player.dispose);
          const deadline = Duration(seconds: 5);
          Future<SequenceStream> add(ByteAudioInput input, String file) async {
            final item = await player.openStream(input);
            await item.write(
              Uint8List.sublistView(
                await rootBundle.load('assets/audio/$file'),
              ),
            );
            await item.endInput();
            return item;
          }

          Future<List<List<String>>> devices(String kind) async {
            final result = await Process.run('pactl', ['list', 'short', kind]);
            expect(result.exitCode, 0, reason: result.stderr.toString());
            return result.stdout
                .toString()
                .trim()
                .split('\n')
                .map((line) => line.split('\t'))
                .toList();
          }

          Future<Map<String, String>> checkedSinks() async {
            final rows = await devices('sinks');
            final actual = {for (final row in rows) row[1]: row[3]};
            expect(actual[origin], specs[origin]);
            expect(actual[target], specs[target]);
            return {for (final row in rows) row[0]: row[1]};
          }

          final endpoints = <String?>[];
          final formats = <String>[];
          late String inputId;
          probe.output.afterOpen = (_) async {
            final input = (await devices('sink-inputs')).single;
            inputId = input[0];
            formats.add(input[4]);
            endpoints.add((await checkedSinks())[input[1]]);
          };
          await player.pause();
          final first = await add(
            const OggOpusInput(),
            move ? 'opus_independent_first.ogg' : 'opus_mono.ogg',
          );
          final second = await add(
            const OggOpusInput(),
            'opus_independent_first.ogg',
          );
          await probe.output.successorSubmitted.future.timeout(deadline);
          expect(probe.output.marked, [1]);
          final waiting = sameFormat
              ? add(const OggOpusInput(), 'opus_mono.ogg')
              : add(const Mp3Input(), 'tone.mp3');
          expect(probe.output.decoderCount, 2);
          if (move) {
            final progress = first.snapshots.firstWhere(
              (s) => s.position.inMilliseconds >= 90,
            );
            await player.resume();
            await progress.timeout(deadline);
            expect(first.snapshot!.position.inMilliseconds, lessThan(1000));
          }
          final change = await Process.run('pactl', [
            if (move) ...['move-sink-input', inputId] else 'set-default-sink',
            target,
          ]);
          expect(change.exitCode, 0, reason: change.stderr.toString());
          await checkedSinks();
          for (final item in [first, second]) {
            expect(
              (await item.done.timeout(deadline)).error?.code,
              'routeChanged',
            );
            expect(item.snapshot?.buffered, Duration.zero);
          }
          final next = await waiting.timeout(deadline);
          if (!move) {
            // 旧输出只有第一段完成标记。等新设备接收完整后继，避免只检查开流前的空快照。
            await probe.output.secondMark.future.timeout(deadline);
            expect(probe.output.marked, [1, 2]);
            expect(next.snapshot?.state, AudioState.paused);
            expect(next.snapshot?.position, Duration.zero);
            await player.resume();
          }
          expect(
            (await next.done.timeout(deadline)).outcome,
            AudioOutcome.completed,
          );
          final current = await Process.run('pactl', ['get-default-sink']);
          expect(current.exitCode, 0);
          final expected = move ? origin : target;
          expect(current.stdout.toString().trim(), expected);
          expect(endpoints, [origin, expected]);
          if (sameFormat) {
            expect(probe.output.formats, [(48000, 1), (48000, 1)]);
            expect(formats, [
              for (final endpoint in [origin, expected])
                endpoint == 'replacement'
                    ? specs[endpoint]
                    : 's16le 1ch 48000Hz',
            ]);
            debugPrint('PULSE_RECOVERY endpoints=$endpoints inputs=$formats');
          }
          expect(player.needsRecreation, isFalse);
          expect(probe.output.opened, [1, 2]);
          expect(probe.output.decoderCount, 3);
        },
      );
    }
  } else if (const bool.hasEnvironment('WAVE_FILES')) {
    decoded.main();
  } else {
    pcm.main();
  }
}

Future<String> pactl(List<String> args) async {
  final result = await Process.run('pactl', args);
  expect(result.exitCode, 0, reason: result.stderr.toString());
  return result.stdout.toString().trim();
}

void _beforeFirstFrame() {
  testWidgets('route change before Ogg headers complete', (_) async {
    const deadline = Duration(seconds: 5);
    await pactl(['set-default-sink', 'sequence']);
    addTearDown(() async {
      await pactl(['set-default-sink', 'sequence']);
    });
    final bytes = Uint8List.sublistView(
      await rootBundle.load('assets/audio/opus_mono.ogg'),
    );
    final direct = await StreamAudioPlayer.create();
    addTearDown(direct.dispose);
    final config = AudioStreamConfig(input: const OggOpusInput());
    final old = await direct.start(config);
    final sequence = await AudioSequence.create();
    addTearDown(sequence.dispose);
    await sequence.pause();
    final pending = await sequence.openStream(const OggOpusInput());
    // 两者只收到 OggS，独立解码器还没有 PCM，尚未绑定共享输出。
    final prefix = Uint8List.sublistView(bytes, 0, 4);
    await old.write(prefix);
    await pending.write(prefix);
    expect(await pactl(['list', 'short', 'sink-inputs']), isEmpty);
    await pactl(['set-default-sink', 'mono']);
    expect((await old.done.timeout(deadline)).error?.code, 'routeChanged');
    expect(old.snapshot.position, Duration.zero);
    expect(await pactl(['list', 'short', 'sink-inputs']), isEmpty);

    final ready = pending.snapshots.firstWhere(
      (s) => s.buffered > Duration.zero,
    );
    await pending.write(Uint8List.sublistView(bytes, 4));
    await pending.endInput();
    await ready.timeout(deadline);
    final sinks = await pactl(['list', 'short', 'sinks']);
    final mono = sinks
        .split('\n')
        .map((s) => s.split('\t'))
        .singleWhere((s) => s[1] == 'mono');
    final input = await pactl(['list', 'short', 'sink-inputs']);
    expect(input.split('\n').single.split('\t')[1], mono.first);
    await sequence.resume();
    expect(
      (await pending.done.timeout(deadline)).outcome,
      AudioOutcome.completed,
    );
    expect(pending.snapshot!.position, const Duration(milliseconds: 300));

    final next = await direct.start(config);
    await next.write(bytes);
    await next.endInput();
    expect((await next.done.timeout(deadline)).outcome, AudioOutcome.completed);
    expect(next.snapshot.position, const Duration(milliseconds: 300));
  });
}

void _stalledOgg({required bool changeRoute}) {
  final error = changeRoute ? 'routeChanged' : 'outputStalled';
  for (final shared in [false, true]) {
    testWidgets(
      'suspended Ogg output isolates attached streams ($error, shared=$shared)',
      (_) async {
        const deadline = Duration(seconds: 5);
        final probe = SequenceProbe(StreamAudioPlatform.instance);
        StreamAudioPlatform.instance = probe;
        addTearDown(() => StreamAudioPlatform.instance = probe.backend);
        final player = await AudioSequence.create(
          buffers: AudioBufferLimits(
            inputCapacityBytes: 8192,
            maxWriteBytes: 997,
          ),
        );
        addTearDown(player.dispose);
        Future<void> suspend(bool value) async {
          await pactl(['suspend-sink', 'sequence', value ? '1' : '0']);
        }

        final endpoints = <String>[];
        if (changeRoute) {
          addTearDown(() async {
            await pactl(['set-default-sink', 'sequence']);
          });
          probe.output.afterOpen = (_) async {
            final sinks = await pactl(['list', 'short', 'sinks']);
            final input = await pactl(['list', 'short', 'sink-inputs']);
            final index = input.split('\n').single.split('\t')[1];
            endpoints.add(
              sinks
                  .split('\n')
                  .map((row) => row.split('\t'))
                  .singleWhere((row) => row[0] == index)[1],
            );
          };
        }

        Future<void> feed(SequenceStream stream, String file) async {
          final data = Uint8List.sublistView(
            await rootBundle.load('assets/audio/$file'),
          );
          for (var i = 0; i < data.length; i += 997) {
            await stream.write(
              Uint8List.sublistView(data, i, (i + 997).clamp(0, data.length)),
            );
          }
        }

        Future<SequenceStream> addShort(String file) async {
          final item = await player.openStream(const OggOpusInput());
          await feed(item, file);
          await item.endInput();
          return item;
        }

        await player.pause();
        final marked = Completer<void>();
        probe.output.onMark = (_) {
          if (!marked.isCompleted) marked.complete();
        };
        final ready = Completer<void>();
        probe.output.onSuccessorWrite = (_) {
          if (!ready.isCompleted) ready.complete();
        };
        final head = await addShort('opus_mono.ogg');
        final second = await player.openStream(const OggOpusInput());
        // 同格式长段受背压时还不能开第三段。异格式短段可以先封口并等新设备。
        final file = shared ? 'opus_speech_8s.ogg' : 'opus_stereo.ogg';
        final write = feed(second, file);
        if (!shared) {
          await write;
          await second.endInput();
        }
        // 后继首块可早于前段解码结束，必须分别观察两端。
        await Future.wait([marked.future, ready.future]).timeout(deadline);
        if (shared) {
          await probe.output.successorSubmitted.future.timeout(deadline);
        }
        expect(probe.output.successorSubmitted.isCompleted, shared);
        final waiting = shared ? null : addShort(file);
        expect(probe.output.decoderCount, 2);
        expect(probe.output.marked, [1]);
        await suspend(true);
        addTearDown(() => suspend(false));
        await player.resume();
        final timeout = changeRoute ? deadline : const Duration(seconds: 13);
        // 在切换前监听写入失败，避免旧代通知先于 pactl 退出到达。
        final blocked = shared
            ? expectLater(
                write.timeout(timeout),
                throwsA(
                  isA<AudioException>().having((e) => e.code, 'code', error),
                ),
              )
            : null;
        if (changeRoute) {
          final sinks = await pactl(['list', 'short', 'sinks']);
          expect(
            sinks
                .split('\n')
                .singleWhere((row) => row.split('\t')[1] == 'sequence'),
            endsWith('SUSPENDED'),
          );
          await pactl(['set-default-sink', 'replacement']);
        }
        if (blocked != null) await blocked;
        for (final item in [head, if (shared) second]) {
          expect((await item.done.timeout(timeout)).error?.code, error);
          expect(item.snapshot!.buffered, Duration.zero);
        }
        await suspend(false);
        final third = await (waiting ?? addShort('opus_mono.ogg')).timeout(
          deadline,
        );
        for (final item in [if (!shared) second, third]) {
          expect(
            (await item.done.timeout(deadline)).outcome,
            AudioOutcome.completed,
          );
          expect(item.snapshot!.position, const Duration(milliseconds: 300));
        }
        expect(probe.output.decoderCount, 3);
        expect(probe.output.opened, [1, 2]);
        expect(probe.output.formats, [(48000, 1), (48000, shared ? 1 : 2)]);
        if (changeRoute) expect(endpoints, ['sequence', 'replacement']);
        expect(probe.output.marked, shared ? [1, 2] : [1, 2, 2]);
      },
    );
  }
}

// 每个非零样本唯一标识一个源帧。撤销段使用独立的负值。
void _freezeWave() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('pause and withdraw at an observed playback position', (_) async {
    final data = ByteData(48000);
    for (var i = 0; i < 24000; i++) {
      data.setInt16(i * 2, i + 1, Endian.little);
    }
    final wave = DesktopWave((report) => DesktopWaveBackend(report, true));
    final tail = Int16List(2400)..fillRange(0, 2400, -15000);
    final input = PcmInput(sampleRate: 48000, channels: 1);
    final probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    addTearDown(() => StreamAudioPlatform.instance = probe.backend);
    const count = int.fromEnvironment('PULSE_ROUNDS', defaultValue: 1);
    for (var round = 0; round < count; round++) {
      for (final withdraw in [false, true]) {
        final player = await AudioSequence.create(
          buffers: AudioBufferLimits(
            decodedCapacity: const Duration(milliseconds: 600),
          ),
        );
        try {
          final output = probe.output;
          int? frozen;
          output.holdCursor = (frame) async {
            frozen = frame;
            return frame;
          };
          await player.pause();
          final kept = await player.openStream(input);
          await kept.write(data.buffer.asUint8List());
          await kept.endInput();
          SequenceStream? removed;
          if (withdraw) {
            removed = await player.openStream(input);
            await removed.write(tail.buffer.asUint8List());
            await removed.endInput();
            await output.secondMark.future.timeout(const Duration(seconds: 3));
          }
          final progress = kept.snapshots.firstWhere(
            (s) => s.position.inMilliseconds >= 90,
          );
          await player.resume();
          await progress.timeout(const Duration(seconds: 4));
          await Future<void>.delayed(Duration(milliseconds: (round * 3) % 10));
          await player.pause();
          final position = kept.snapshot!.position.inMicroseconds;
          if (removed != null) {
            await removed.stop();
            expect((await removed.done).outcome, AudioOutcome.stopped);
          }
          await Future<void>.delayed(const Duration(milliseconds: 120));
          await player.resume();
          expect((await kept.done).outcome, AudioOutcome.completed);
          expect(kept.snapshot!.position, const Duration(milliseconds: 500));
          expect(output.openCount, withdraw ? 2 : 1);
          // 驱动只归还完整块。撤销时另计冻结块内已消费的完整帧。
          final (submitted, returned, prefix) = await wave.captureOutput();
          expect(returned.isEven && prefix.isEven, isTrue);
          final consumed = returned + prefix;
          expect(consumed, (frozen ?? 24000) * 2);
          final source = data.buffer.asUint8List();
          expect(
            Uint8List.sublistView(submitted, 0, consumed),
            Uint8List.sublistView(source, 0, consumed),
          );
          var drained = 0;
          if (withdraw) {
            final (replay, collected, _) = await wave.captureOutput();
            drained = collected;
            expect(drained, replay.length);
            expect(replay, Uint8List.sublistView(source, consumed));
          }
          expect(consumed + drained, source.length);
          debugPrint(
            'PULSE_DEVICE round=$round withdraw=$withdraw '
            'returnedBytes=$returned prefixBytes=$prefix drainedBytes=$drained',
          );
          debugPrint(
            'PULSE_FREEZE withdraw=$withdraw positionUs=$position frozen=$frozen',
          );
          await Future<void>.delayed(const Duration(milliseconds: 150));
        } finally {
          await player.dispose();
        }
      }
    }
  });
}

// 用连续非零帧号区分原始前缀、被移除的区间和恢复的两段。
void _freezeThree() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('withdraw each of three already queued PCM segments', (_) async {
    const ends = [0, 12000, 19200, 24000];
    final data = ByteData(ends.last * 2);
    for (var i = 0; i < ends.last; i++) {
      data.setInt16(i * 2, i + 1, Endian.little);
    }
    final source = data.buffer.asUint8List();
    final wave = DesktopWave((report) => DesktopWaveBackend(report, true));
    final probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    addTearDown(() => StreamAudioPlatform.instance = probe.backend);
    const rounds = int.fromEnvironment('PULSE_ROUNDS', defaultValue: 1);
    for (var round = 0; round < rounds; round++) {
      for (var removed = 0; removed < 3; removed++) {
        final player = await AudioSequence.create(
          prefetchThirdPcm: true,
          buffers: AudioBufferLimits(
            decodedCapacity: const Duration(milliseconds: 600),
          ),
        );
        try {
          final output = probe.output;
          expect(output.maxPendingPcmBoundaries, greaterThanOrEqualTo(3));
          late int cursor;
          output.holdCursor = (frame) async => cursor = frame;
          await player.pause();
          final items = <SequenceStream>[];
          for (var i = 0; i < 3; i++) {
            final item = await player.openStream(
              PcmInput(sampleRate: 48000, channels: 1),
            );
            items.add(item);
            await item.write(
              Uint8List.sublistView(source, ends[i] * 2, ends[i + 1] * 2),
            );
            await item.endInput();
          }
          expect(output.marked, [1, 1, 1]);
          final progress = items.first.snapshots.firstWhere(
            (s) => s.position.inMilliseconds >= 90,
          );
          await player.resume();
          await progress.timeout(const Duration(seconds: 4));
          await Future<void>.delayed(Duration(milliseconds: round * 3 % 10));
          await player.pause();
          await items[removed].stop();
          expect(cursor, inExclusiveRange(0, ends[1]));
          await Future<void>.delayed(const Duration(milliseconds: 120));
          await player.resume();
          for (var i = 0; i < 3; i++) {
            final result = await items[i].done.timeout(
              const Duration(seconds: 4),
            );
            expect(
              result.outcome,
              i == removed ? AudioOutcome.stopped : AudioOutcome.completed,
            );
            final frames = i == removed
                ? (i == 0 ? cursor : 0)
                : ends[i + 1] - ends[i];
            expect(
              items[i].snapshot!.position.inMicroseconds,
              frames * 1000000 ~/ 48000,
            );
          }
          expect(output.marked, [1, 1, 1, 2, 2]);
          final (initial, returned, prefix) = await wave.captureOutput();
          final (replay, drained, _) = await wave.captureOutput();
          expect(returned + prefix, cursor * 2);
          expect(initial, source);
          final expected = BytesBuilder();
          if (removed > 0) {
            expected.add(
              Uint8List.sublistView(source, cursor * 2, ends[removed] * 2),
            );
          }
          expected.add(Uint8List.sublistView(source, ends[removed + 1] * 2));
          expect(replay, expected.takeBytes());
          expect(drained, replay.length);
          debugPrint(
            'PULSE_THREE round=$round removed=$removed frozen=$cursor '
            'returnedBytes=$returned prefixBytes=$prefix drainedBytes=$drained',
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
        } finally {
          await player.dispose();
        }
      }
    }
  });
}
