import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'compressed_test.dart' show decode;
import 'route_contract_test.dart' show injectRouteChange;
import 'support/sequence_probe.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late AudioSequence sequence;
  late SequenceProbe probe;
  setUp(() async {
    probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    sequence = await AudioSequence.create();
  });
  tearDown(() async {
    StreamAudioPlatform.instance = probe.backend;
    await sequence.dispose();
  });

  Future<Uint8List> load(String file) async =>
      (await rootBundle.load('assets/audio/$file')).buffer.asUint8List();
  Future<SequenceStream> add(ByteAudioInput input, Uint8List bytes) async {
    final stream = await sequence.openStream(input);
    for (var start = 0; start < bytes.length; start += 379) {
      await stream.write(
        Uint8List.sublistView(
          bytes,
          start,
          (start + 379).clamp(0, bytes.length),
        ),
      );
    }
    await stream.endInput();
    return stream;
  }

  Future<void> check(SequenceStream stream, int position) async {
    final result = await stream.done.timeout(const Duration(seconds: 10));
    expect(
      result.outcome,
      AudioOutcome.completed,
      reason: result.error.toString(),
    );
    expect(stream.snapshot!.position.inMicroseconds, position);
  }

  for (final (kind, input, file) in const [
    ('mp3', Mp3Input(), 'tone.mp3'),
    ('adts', AdtsInput(), 'tone.aac'),
    ('oggOpus', OggOpusInput(), 'opus_mono.ogg'),
  ]) {
    testWidgets(
      '$kind independent decoders preserve both clocks on one output',
      (_) async {
        final bytes = await load(file);
        final reference = await decode(kind, bytes, 0);
        expect(reference['state'], 'completed');
        final us = reference['positionUs'] as int;
        expect(us, greaterThan(0));
        await sequence.pause();
        final a = await add(input, bytes);
        final b = await add(input, bytes);
        expect(b.snapshot, isNull);
        await sequence.resume();
        await check(a, us);
        await check(b, us);
        expect(probe.output.opened, [1]);
        expect(probe.output.marked, [1, 1]);
      },
    );
  }
  testWidgets('same-rate MP3 channel changes reopen PCM in both directions', (
    _,
  ) async {
    final mono = await load('tone.mp3');
    final stereo = await load('tone_stereo24.mp3');
    final monoUs = (await decode('mp3', mono, 0))['positionUs'] as int;
    final stereoUs = (await decode('mp3', stereo, 0))['positionUs'] as int;
    expect(monoUs, greaterThan(0));
    expect(stereoUs, greaterThan(0));
    await sequence.pause();
    final a = await add(const Mp3Input(), mono);
    final b = await add(const Mp3Input(), stereo);
    await sequence.resume();
    final c = await add(const Mp3Input(), mono);
    await check(a, monoUs);
    await check(b, stereoUs);
    await check(c, monoUs);
    expect(probe.output.formats, [(24000, 1), (24000, 2), (24000, 1)]);
    expect(probe.output.marked, [1, 2, 3]);
  });

  testWidgets('cancel an unsealed short request after boundary starvation', (
    _,
  ) async {
    final input = PcmInput(sampleRate: 48000, channels: 1);
    await sequence.pause();
    final head = await add(input, Uint8List(1152));
    final cancelled = await sequence.openStream(input);
    await sequence.resume();
    await check(head, 12000);
    await cancelled.write(Uint8List(1152));
    // 第二段只交付 12 ms，低于恢复水位。在取消后、旧输出释放前申请第三段。
    final gate = Completer<void>();
    probe.output.holdStop = gate.future;
    final stopping = cancelled.stop();
    late final SequenceStream next;
    late final Future<void> writing;
    try {
      next = await sequence.openStream(input);
      writing = next.write(Uint8List(2304));
      // 给旧代 done 的订阅和新代打开任务一次执行机会，停止回执仍被拦住。
      await Future<void>.delayed(Duration.zero);
      expect(probe.output.opened, [1]);
      expect(next.snapshot, isNull);
    } finally {
      gate.complete();
    }
    await stopping;
    await writing;
    await next.endInput();
    expect((await cancelled.done).outcome, AudioOutcome.stopped);
    expect(cancelled.snapshot!.position, Duration.zero);
    await check(next, 24000);
    expect(probe.output.opened, [1, 2]);
    expect(probe.output.marked, [1, 2]);
  });

  testWidgets('independent Ogg headers, pre-skip and final granules', (
    _,
  ) async {
    final a = await add(
      const OggOpusInput(),
      await load('opus_independent_first.ogg'),
    );
    final b = await add(
      const OggOpusInput(),
      await load('opus_independent_second.ogg'),
    );
    await check(a, 1000000);
    await check(b, 1720000);
    expect(probe.output.marked, [1, 1]);
  });
  testWidgets('MP3 to ADTS shares matching PCM, Ogg rate change drains', (
    _,
  ) async {
    final a = await add(const Mp3Input(), await load('tone.mp3'));
    final b = await add(const AdtsInput(), await load('tone.aac'));
    final c = await add(const OggOpusInput(), await load('opus_mono.ogg'));
    for (final stream in [a, b, c]) {
      expect(
        (await stream.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
    }
    expect(probe.output.marked, [1, 1, 2]);
    expect(probe.output.opened, [1, 2]);
  });
  testWidgets(
    'cancel decoder creation and reuse its slot without losing the head',
    (_) async {
      await sequence.pause();
      final first = await add(
        const OggOpusInput(),
        await load('opus_mono.ogg'),
      );
      final pending = sequence.openStream(const Mp3Input());
      expect(probe.output.decoderCount, 2);
      sequence.cancelPendingOpen();
      await expectLater(
        pending,
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'cancelled'),
        ),
      );
      expect(sequence.currentStream, first);
      final next = await add(const OggOpusInput(), await load('opus_mono.ogg'));
      await sequence.resume();
      await check(first, 300000);
      await check(next, 300000);
      expect(probe.output.decoderCount, 3);
      expect(probe.output.opened, [1]);
      expect(probe.output.marked, [1, 1]);
    },
  );
  for (final stopFirst in [true, false]) {
    testWidgets('withdraw submitted decoder, stopFirst=$stopFirst', (_) async {
      await sequence.dispose();
      sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(decodedCapacity: const Duration(seconds: 1)),
      );
      final bytes = await load('opus_mono.ogg');
      await sequence.pause();
      final first = await add(const OggOpusInput(), bytes);
      final second = await add(const OggOpusInput(), bytes);
      await probe.output.secondMark.future.timeout(const Duration(seconds: 5));
      final removed = stopFirst ? first : second;
      final kept = stopFirst ? second : first;
      await removed.stop();
      expect((await removed.done).outcome, AudioOutcome.stopped);
      await sequence.resume();
      await check(kept, 300000);
      expect(probe.output.opened, [1, 2]);
    });
  }
  testWidgets('repeated withdrawal replays a sealed multi-block Ogg window', (
    _,
  ) async {
    const timeout = Duration(seconds: 5);
    await sequence.dispose();
    sequence = await AudioSequence.create(
      buffers: AudioBufferLimits(decodedCapacity: const Duration(seconds: 2)),
    );
    await sequence.pause();
    // 82,560 帧单声道共 165,120 字节，每次恢复都需要三次提交。
    final kept = await add(
      const OggOpusInput(),
      await load('opus_independent_second.ogg'),
    );
    final pcm = PcmInput(sampleRate: 48000, channels: 1);
    final first = await add(pcm, Uint8List(960));
    await probe.output.secondMark.future.timeout(timeout);
    await first.stop().timeout(timeout);
    expect((await first.done).outcome, AudioOutcome.stopped);

    final submitted = Completer<int>();
    probe.output.afterWrite = (generation, bytes) async {
      submitted.complete(generation);
    };
    final second = await add(pcm, Uint8List(960));
    expect(await submitted.future.timeout(timeout), 2);
    await second.stop().timeout(timeout);
    expect((await second.done).outcome, AudioOutcome.stopped);
    await sequence.resume();
    await check(kept, 1720000);
    expect(probe.output.opened, [1, 2, 3]);
    expect(probe.output.decoderCount, 1);
    expect(probe.output.marked, containsAllInOrder([1, 1, 2, 3]));
  });

  if (Platform.isAndroid) {
    for (final silent in [true, false]) {
      final phase = silent
          ? 'before freeze without callback'
          : 'while freeze samples a playing track';
      testWidgets('Android route loss $phase', (_) async {
        const channel = MethodChannel('dev.streamaudio/example-reliability');
        const timeout = Duration(seconds: 5);
        await sequence.pause();
        final first = await add(
          const OggOpusInput(),
          await load('opus_mono.ogg'),
        );
        final second = await add(
          PcmInput(sampleRate: 48000, channels: 1),
          Uint8List(9600),
        );
        await probe.output.secondMark.future.timeout(timeout);
        final started = first.snapshots.firstWhere(
          (s) => s.position > Duration.zero,
        );
        await sequence.resume();
        await started.timeout(timeout);
        if (silent) {
          await channel.invokeMethod<void>(
            'probeRouteBaseline',
            'stalePlaying',
          );
        }
        final stopping = second.stop();
        if (!silent) {
          // 调试宿主在输出线程确认 freeze 仍在等待，才投递路由失效。
          await channel
              .invokeMethod<void>('probeRouteBaseline', 'freezeLoss')
              .timeout(timeout);
        }
        await stopping.timeout(timeout);
        for (final item in [first, second]) {
          expect(
            (await item.done.timeout(timeout)).error?.code,
            'routeChanged',
          );
        }
        final next = await add(
          PcmInput(sampleRate: 24000, channels: 1),
          Uint8List(9600),
        );
        await check(next, 200000);
        expect(probe.output.opened, [1, 2]);
      });
    }

    testWidgets('repeated withdrawal across the Android decoder ring end', (
      _,
    ) async {
      const channel = MethodChannel('dev.streamaudio/example-reliability');
      const timeout = Duration(seconds: 10);
      await sequence.dispose();
      sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(
          // 输出输入环容纳完整参考，解码器恢复窗口仍只有 240000 + 65536 字节。
          inputCapacityBytes: 1048576,
          decodedCapacity: const Duration(milliseconds: 2500),
        ),
      );
      final kept = await add(
        const OggOpusInput(),
        await load('opus_speech_8s.ogg'),
      );
      final pcm = PcmInput(sampleRate: 48000, channels: 1);
      final first = await add(pcm, Uint8List(960)..fillRange(0, 960, 1));
      await probe.output.secondMark.future.timeout(timeout);
      await sequence.pause();
      final secondReady = Completer<void>();
      final finalReady = Completer<void>();
      probe.output.onMark = (generation) {
        if (generation == 2 && probe.output.markCount == 4) {
          secondReady.complete();
        }
        if (generation == 3) finalReady.complete();
      };
      final cursors = <int>[];
      final matched = <int>[];
      Future<void> verify() async {
        matched.add((await channel.invokeMethod<int>('checkReplayWindow'))!);
      }

      probe.output.holdCursor = (cursor) async {
        cursors.add(cursor);
        await verify();
        return cursor;
      };
      await first.stop().timeout(timeout);
      final second = await add(pcm, Uint8List(960)..fillRange(0, 960, 2));
      await secondReady.future.timeout(timeout);
      await second.stop().timeout(timeout);
      await finalReady.future.timeout(timeout);
      await verify();
      expect(cursors, [inInclusiveRange(264000, 305535), 0]);
      final remaining = (384000 - cursors.first) * 2;
      expect(matched, [remaining, remaining, remaining]);
      expect(probe.output.marked, [1, 1, 2, 2, 3]);
      expect(probe.output.decoderCount, 1);
      await sequence.resume();
      await check(kept, 8000000);
      debugPrint('REPLAY_WINDOW cursors=$cursors matchedBytes=$matched');
    });
  }

  testWidgets('stop before output open reply lets queued audio start', (
    _,
  ) async {
    const timeout = Duration(seconds: 5);
    final opened = Completer<void>();
    final reply = Completer<void>();
    probe.output.afterOpen = (generation) async {
      if (generation != 1) return;
      opened.complete();
      await reply.future;
    };
    try {
      final head = await add(const Mp3Input(), await load('tone.mp3'));
      await opened.future.timeout(timeout);
      final next = await add(const OggOpusInput(), await load('opus_mono.ogg'));
      await head.stop().timeout(timeout);
      expect((await head.done).outcome, AudioOutcome.stopped);
      // 不释放旧代回执，后继必须已经能完整排空。
      await check(next, 300000);
      expect(probe.output.opened, [1, 2]);
      expect(probe.output.marked, [2]);
    } finally {
      reply.complete();
    }
  });

  testWidgets('withdraw MP3 while sealed PCM successor is being submitted', (
    _,
  ) async {
    const timeout = Duration(seconds: 5);
    await sequence.dispose();
    sequence = await AudioSequence.create(
      buffers: AudioBufferLimits(maxWriteBytes: 4096),
    );
    final mark = Completer<void>();
    final submitted = Completer<int>();
    final ack = Completer<void>();
    final restored = BytesBuilder();
    probe.output.holdFirstMark = mark.future;
    probe.output.afterWrite = (generation, data) async {
      if (generation == 1) {
        submitted.complete(data.length);
        await ack.future;
      } else {
        restored.add(data);
      }
    };
    try {
      await sequence.pause();
      final first = await add(const Mp3Input(), await load('tone.mp3'));
      final data = Uint8List.fromList(List.generate(9600, (i) => i % 17));
      final next = await add(PcmInput(sampleRate: 24000, channels: 1), data);
      // 标记和写入均由真实输出接收，只延迟回执以固定撤销时机。
      mark.complete();
      expect(await submitted.future.timeout(timeout), 4096);
      await first.stop().timeout(timeout);
      expect((await first.done).outcome, AudioOutcome.stopped);
      await probe.output.secondMark.future.timeout(timeout);
      ack.complete();
      await sequence.resume();
      await check(next, 200000);
      expect(restored.takeBytes(), orderedEquals(data));
      expect(probe.output.marked, [1, 2]);
      expect(probe.output.opened, [1, 2]);
    } finally {
      if (!mark.isCompleted) mark.complete();
      if (!ack.isCompleted) ack.complete();
    }
  });

  // Windows 需要两个可切换的端点，常规 windows_all_test 不等待人工操作。
  final windowsSwitch =
      Platform.isWindows && const bool.fromEnvironment('WINDOWS_DECODED_SWITCH');
  if (windowsSwitch || Platform.isMacOS || Platform.isIOS || Platform.isAndroid) {
    testWidgets('route loss reaches an unsealed Ogg successor', (_) async {
      const timeout = Duration(seconds: 5);
      await sequence.dispose();
      sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(
          inputCapacityBytes: 8192,
          maxWriteBytes: 997,
        ),
      );
      await sequence.pause();
      final first = await add(
        const OggOpusInput(),
        await load('opus_mono.ogg'),
      );
      final bytes = await load('opus_speech_8s.ogg');
      final second = await sequence.openStream(const OggOpusInput());
      var accepted = 0;
      Future<void> feed() async {
        while (accepted < bytes.length) {
          final end = (accepted + 997).clamp(0, bytes.length);
          await second.write(Uint8List.sublistView(bytes, accepted, end));
          accepted = end;
        }
      }

      final rejected = expectLater(
        feed(),
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'routeChanged'),
        ),
      );
      await probe.output.successorSubmitted.future.timeout(timeout);
      // 等输入环填满，保持第二段的写入在途，不发送 EOF。
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final blocked = accepted;
      expect(blocked, inExclusiveRange(0, bytes.length));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(accepted, blocked);
      expect(probe.output.marked, [1]);
      if (windowsSwitch) {
        expect(probe.output.opened, [1]);
        expect(probe.output.decoderCount, 2);
        debugPrint('WINDOWS_DECODED_SWITCH_READY accepted=$blocked');
        await rejected.timeout(const Duration(seconds: 30));
        expect(accepted, blocked);
      } else {
        await injectRouteChange().timeout(timeout);
        await rejected.timeout(timeout);
      }
      for (final item in [first, second]) {
        expect((await item.done.timeout(timeout)).error?.code, 'routeChanged');
        if (windowsSwitch) expect(item.snapshot?.buffered, Duration.zero);
      }
      final next = await add(const OggOpusInput(), await load('opus_mono.ogg'));
      await check(next, 300000);
      expect(probe.output.opened, [1, 2]);
      expect(probe.output.marked, [1, 2]);
      if (windowsSwitch) {
        expect(probe.output.decoderCount, 3);
        expect(sequence.needsRecreation, isFalse);
      }
    });
  }

  if (Platform.isMacOS || Platform.isIOS) {
    for (final loseRoute in [false, true]) {
      testWidgets('partial stereo ADTS delivery, route loss=$loseRoute', (
        _,
      ) async {
        const timeout = Duration(seconds: 5);
        final bytes = await load('tone_stereo.aac');
        // 每段 16 个 1024 帧的立体声包。暂停时两段共用 500 ms，第二段只能部分写入。
        const segmentBytes = 16 * 1024 * 4;
        const capacity = 48000 * 4 ~/ 2;
        final blocked = Completer<int>();
        var sent = segmentBytes;
        probe.output.onSuccessorWrite = (count) {
          sent += count;
          if (sent > capacity && !blocked.isCompleted) blocked.complete(count);
        };
        await sequence.pause();
        final first = await add(const AdtsInput(), bytes);
        final second = await add(const AdtsInput(), bytes);
        final length = await blocked.future.timeout(timeout);
        expect(length, greaterThan(1024 * 4));
        expect(sent - length, lessThan(capacity));
        expect(probe.output.marked, [1]);
        if (loseRoute) {
          await injectRouteChange().timeout(timeout);
          for (final item in [first, second]) {
            expect(
              (await item.done.timeout(timeout)).error?.code,
              'routeChanged',
            );
          }
          final next = await add(
            const OggOpusInput(),
            await load('opus_mono.ogg'),
          );
          await check(next, 300000);
        } else {
          await first.stop().timeout(timeout);
          expect((await first.done).outcome, AudioOutcome.stopped);
          await sequence.resume();
          await check(second, segmentBytes ~/ 4 * 1000000 ~/ 48000);
          expect(sent, 2 * segmentBytes);
        }
        expect(probe.output.opened, [1, 2]);
        expect(probe.output.marked, [1, 2]);
      });
    }
  }
  if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
    testWidgets('pause during opening resume holds both segments at zero', (
      _,
    ) async {
      const timeout = Duration(seconds: 5);
      final opened = Completer<void>();
      final openReply = Completer<void>();
      final resumed = Completer<void>();
      final resumeReply = Completer<void>();
      probe.output.afterOpen = (_) async {
        opened.complete();
        await openReply.future;
      };
      probe.output.afterResume = (_) async {
        if (resumed.isCompleted) return;
        resumed.complete();
        await resumeReply.future;
      };
      await sequence.pause();
      try {
        final head = await add(
          const OggOpusInput(),
          await load('opus_mono.ogg'),
        );
        await opened.future.timeout(timeout);
        final tail = await add(
          PcmInput(sampleRate: 48000, channels: 1),
          Uint8List(9600),
        );
        await sequence.resume();
        openReply.complete();
        await resumed.future.timeout(timeout);
        await sequence.pause();
        expect(probe.output.marked, isEmpty);
        resumeReply.complete();
        await probe.output.secondMark.future.timeout(timeout);
        expect(head.snapshot!.state, AudioState.paused);
        expect(head.snapshot!.position, Duration.zero);
        expect(await probe.output.factory.freezePcm(1).timeout(timeout), 0);
        await sequence.resume();
        await check(head, 300000);
        await check(tail, 100000);
        expect(probe.output.opened, [1]);
        expect(probe.output.marked, [1, 1]);
      } finally {
        if (!openReply.isCompleted) openReply.complete();
        if (!resumeReply.isCompleted) resumeReply.complete();
      }
    });

    testWidgets('pending resume survives withdrawal of the PCM successor', (
      _,
    ) async {
      const timeout = Duration(seconds: 5);
      await sequence.pause();
      final kept = await add(const OggOpusInput(), await load('opus_mono.ogg'));
      final removed = await add(
        PcmInput(sampleRate: 48000, channels: 1),
        Uint8List(9600),
      );
      await probe.output.secondMark.future.timeout(timeout);
      final resumed = Completer<void>();
      final release = Completer<void>();
      probe.output.afterResume = (generation) async {
        if (generation != 1) return;
        resumed.complete();
        await release.future;
      };
      try {
        final pending = sequence.resume();
        await resumed.future.timeout(timeout);
        await expectLater(
          sequence.pause(),
          throwsA(isA<AudioException>().having((e) => e.code, 'code', 'busy')),
        );
        await Future.wait([pending, removed.stop()]).timeout(timeout);
        release.complete();
        expect((await removed.done).outcome, AudioOutcome.stopped);
        await check(kept, 300000);
        expect(probe.output.opened, [1, 2]);
        expect(probe.output.marked, [1, 1, 2]);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    });

    testWidgets('resume during withdrawal leaves the frozen output silent', (
      _,
    ) async {
      const timeout = Duration(seconds: 5);
      await sequence.pause();
      final kept = await add(const OggOpusInput(), await load('opus_mono.ogg'));
      final removed = await add(
        PcmInput(sampleRate: 48000, channels: 1),
        Uint8List(9600),
      );
      await probe.output.secondMark.future.timeout(timeout);
      final frozen = Completer<int>();
      final release = Completer<void>();
      probe.output.holdCursor = (cursor) async {
        frozen.complete(cursor);
        await release.future;
        return cursor;
      };
      final stopping = removed.stop();
      try {
        expect(await frozen.future.timeout(timeout), 0);
        await sequence.resume();
        // 保持第一代存活超过起播水位，再从原生输出直接读取播放头。
        await Future<void>.delayed(const Duration(milliseconds: 150));
        final observed = await probe.output.factory
            .freezePcm(1)
            .timeout(timeout);
        expect(observed, 0);
        release.complete();
        await stopping.timeout(timeout);
        expect((await removed.done).outcome, AudioOutcome.stopped);
        await check(kept, 300000);
        expect(probe.output.opened, [1, 2]);
        expect(probe.output.marked, [1, 1, 2]);
      } finally {
        if (!release.isCompleted) release.complete();
        await stopping.timeout(timeout);
      }
    });

    testWidgets('route loss during reopen keeps frozen decoder progress', (
      _,
    ) async {
      const timeout = Duration(seconds: 5);
      await sequence.dispose();
      sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(decodedCapacity: const Duration(seconds: 2)),
      );
      await sequence.pause();
      final first = await add(
        const OggOpusInput(),
        await load('opus_independent_first.ogg'),
      );
      final second = await add(
        PcmInput(sampleRate: 48000, channels: 1),
        Uint8List(9600),
      );
      await probe.output.secondMark.future.timeout(timeout);
      final started = first.snapshots.firstWhere(
        (s) => s.position > Duration.zero,
      );
      await sequence.resume();
      await started.timeout(timeout);
      await sequence.pause();

      final opened = Completer<void>();
      final release = Completer<void>();
      late int frames;
      probe.output.holdCursor = (cursor) async => frames = cursor;
      // 保持真实设备和事件通道可用，只暂扣第二代的打开回执。
      probe.output.afterOpen = (generation) async {
        if (generation == 2) {
          opened.complete();
          await release.future;
        }
      };
      try {
        await second.stop().timeout(timeout);
        await opened.future.timeout(timeout);
        expect(frames, inExclusiveRange(0, 48000));
        final expected = Duration(microseconds: frames * 1000000 ~/ 48000);
        expect(first.snapshot?.position, expected);
        await injectRouteChange().timeout(timeout);
        expect((await first.done.timeout(timeout)).error?.code, 'routeChanged');
        expect(first.snapshot?.position, expected);
        expect(first.snapshot?.buffered, Duration.zero);
        release.complete();
        final next = await add(
          PcmInput(sampleRate: 24000, channels: 1),
          Uint8List(9600),
        );
        await check(next, 200000);
        expect(probe.output.opened, [1, 2, 3]);
        expect(probe.output.marked, [1, 1, 3]);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    });
    testWidgets('route loss releases withdrawal before late freeze reply', (
      _,
    ) async {
      const timeout = Duration(seconds: 5);
      await sequence.pause();
      // 两段共 400 ms，暂停时仍可在默认 500 ms 容量中封口。
      final first = await add(
        PcmInput(sampleRate: 48000, channels: 1),
        Uint8List(9600),
      );
      final second = await add(
        const OggOpusInput(),
        await load('opus_mono.ogg'),
      );
      await probe.output.secondMark.future.timeout(timeout);
      final frozen = Completer<int>();
      final release = Completer<void>();
      // 原生冻结已经完成，仅延迟把游标交还给序列。
      probe.output.holdCursor = (cursor) async {
        frozen.complete(cursor);
        await release.future;
        return cursor;
      };
      try {
        final stopping = second.stop();
        expect(await frozen.future.timeout(timeout), 0);
        await injectRouteChange().timeout(timeout);
        await stopping.timeout(timeout);
        for (final item in [first, second]) {
          expect(
            (await item.done.timeout(timeout)).error?.code,
            'routeChanged',
          );
        }
        final next = await add(
          PcmInput(sampleRate: 24000, channels: 1),
          Uint8List(14400),
        );
        expect(probe.output.opened, [1, 2]);
        release.complete();
        await check(next, 300000);
        expect(probe.output.marked, [1, 1, 2]);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    });
    testWidgets('route loss before successor PCM preserves its input', (
      _,
    ) async {
      const timeout = Duration(seconds: 5);
      await sequence.pause();
      final first = await add(
        PcmInput(sampleRate: 24000, channels: 1),
        Uint8List(9600),
      );
      final bytes = await load('opus_mono.ogg');
      final second = await sequence.openStream(const OggOpusInput());
      // 只送出 OggS 的首字节，解码器已经创建，但未绑定旧输出。
      await second.write(Uint8List.sublistView(bytes, 0, 1)).timeout(timeout);
      expect(probe.output.decoderCount, 1);
      expect(probe.output.marked, [1]);
      await injectRouteChange().timeout(timeout);
      expect((await first.done.timeout(timeout)).error?.code, 'routeChanged');
      expect(sequence.currentStream, second);
      await sequence.resume();
      await second.write(Uint8List.sublistView(bytes, 1)).timeout(timeout);
      await second.endInput();
      await check(second, 300000);
      expect(probe.output.opened, [1, 2]);
      expect(probe.output.marked, [1, 2]);
      expect(probe.output.decoderCount, 1);
    });
  }
  for (final (signal, code) in [
    if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS)
      ('route loss', 'routeChanged'),
    if (Platform.isIOS) ...[
      ('interruptionBegan', 'audioInterrupted'),
      ('servicesLost', 'mediaServicesReset'),
      ('servicesReset', 'mediaServicesReset'),
    ],
  ]) {
    testWidgets('$signal invalidates both decoders and permits a new format', (
      _,
    ) async {
      const timeout = Duration(seconds: 5);
      await sequence.pause();
      final first = await add(
        const OggOpusInput(),
        await load('opus_mono.ogg'),
      );
      final second = await add(
        const OggOpusInput(),
        await load('opus_independent_first.ogg'),
      );
      // 300 ms + 1000 ms 超出暂停时的 500 ms 共享容量，第二段仍在解码。
      await probe.output.successorSubmitted.future.timeout(timeout);
      expect(probe.output.marked, [1]);
      // 第三段已排队，但还没有占用解码器，不应收到旧输出的失败。
      final waiting = add(const Mp3Input(), await load('tone.mp3'));
      expect(probe.output.decoderCount, 2);
      if (signal == 'route loss') {
        await injectRouteChange().timeout(timeout);
      } else {
        const notifications = MethodChannel(
          'dev.streamaudio/example-notifications',
        );
        await notifications.invokeMethod<void>(signal).timeout(timeout);
      }
      for (final item in [first, second]) {
        final result = await item.done.timeout(timeout);
        expect(result.outcome, AudioOutcome.failed);
        expect(result.error?.code, code);
        expect(item.snapshot?.buffered, Duration.zero);
      }
      final next = await waiting.timeout(timeout);
      await probe.output.secondMark.future.timeout(timeout);
      expect(next.snapshot?.state, AudioState.paused);
      expect(next.snapshot?.position, Duration.zero);
      await sequence.resume();
      expect(
        (await next.done.timeout(timeout)).outcome,
        AudioOutcome.completed,
      );
      expect(probe.output.opened, [1, 2]);
      expect(probe.output.marked, [1, 2]);
    });
  }
  testWidgets('malformed successor leaves first stream playable', (_) async {
    final a = await add(
      const OggOpusInput(),
      await load('opus_independent_first.ogg'),
    );
    final b = await add(
      const AdtsInput(),
      Uint8List.fromList([0xff, 0xf1, 0x50]),
    );
    expect(
      (await b.done.timeout(const Duration(seconds: 5))).outcome,
      AudioOutcome.failed,
    );
    await check(a, 1000000);
  });
}
