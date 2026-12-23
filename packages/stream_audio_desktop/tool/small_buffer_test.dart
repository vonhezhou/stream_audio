import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_desktop/src/compressed.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

final class _Output implements PcmOutput {
  final bytes = BytesBuilder();
  int returned = 0;

  @override
  void submit(Uint8List data) => bytes.add(data);

  @override
  int collect() {
    final count = returned;
    returned = 0;
    return count;
  }

  @override
  void pause(bool paused) {}
  @override
  void close() {}
}

void _entry(SendPort client) =>
    runWorker(client, (_) => throw StateError('Unexpected output'), null);

final class _Desktop extends DesktopAudio {
  _Desktop() : super('test', _entry, () => true);
}

void main() {
  test('independent decoder acknowledges its actual generation', () async {
    final connection = await _Desktop().create();
    addTearDown(connection.dispose);
    final bytes = await File('../../example/assets/audio/tone.mp3')
        .readAsBytes();
    var received = 0;
    final decoder = await (connection as SequenceDecoderFactory).createDecoder(
      (_, count) async => received += count,
    );
    addTearDown(decoder.dispose);
    final done = decoder.events.firstWhere(
      (event) => event.state == AudioState.completed,
    );
    await decoder.open(7, AudioStreamConfig(input: const Mp3Input()));
    await decoder.write(7, bytes);
    await decoder.endInput(7);
    expect((await done).generation, 7);
    expect(received, 8640 * 2);
  });

  for (final lateError in [false, true]) {
    test(
      'stopped decoder cannot release a new block, lateError=$lateError',
      () async {
        final connection = await _Desktop().create();
        addTearDown(connection.dispose);
        final bytes = await File('../../example/assets/audio/tone.mp3')
            .readAsBytes();
        final old = Completer<void>(), current = Completer<void>();
        final first = Completer<void>(), second = Completer<void>();
        var calls = 0, received = 0;
        final decoder = await (connection as SequenceDecoderFactory)
            .createDecoder((_, count) async {
              if (++calls == 1) {
                first.complete();
                return old.future;
              }
              received += count;
              if (calls == 2) {
                second.complete();
                await current.future;
              }
            });
        addTearDown(decoder.dispose);
        final config = AudioStreamConfig(input: const Mp3Input());
        await decoder.open(1, config);
        await decoder.write(1, bytes);
        await first.future;
        await decoder.stop(1);
        await decoder.open(2, config);
        await decoder.write(2, bytes);
        await second.future;
        final done = decoder.events.firstWhere(
          (event) => event.state == AudioState.completed,
        );
        if (lateError) {
          old.completeError(StateError('late failure'));
        } else {
          old.complete();
        }
        await Future<void>.delayed(Duration.zero);
        await decoder.endInput(2);
        expect(calls, 2);
        current.complete();
        expect((await done).generation, 2);
        expect(received, 8640 * 2);
      },
    );
  }
  const shortFiles = [
    ('tone.mp3', Mp3Input(), 8640),
    ('tone.aac', AdtsInput(), 9216),
    ('opus_mono.ogg', OggOpusInput(), 14400),
  ];
  // 帧数来自 ffprobe 逐帧 nb_samples 求和，避免两条路径同时少解尾帧。
  for (final (asset, input, frames, jitter) in [
    for (final (file, codec, count) in shortFiles) (file, codec, count, false),
    ('opus_speech_8s.ogg', const OggOpusInput(), 384000, false),
    ('tone.mp3', const Mp3Input(), 8640, true),
  ]) {
    test('drain $asset across small ring wraps, jitter=$jitter', () async {
      final data = await File('../../example/assets/audio/$asset')
          .readAsBytes();
      final config = AudioStreamConfig(
        input: input,
        buffers: AudioBufferLimits(
          // 24 kHz 下 5375 微秒为 129 帧，两个 64 帧块后只剩一帧。
          decodedCapacity: jitter
              ? const Duration(microseconds: 5375)
              : const Duration(milliseconds: 7),
          startupWatermark: Duration.zero,
          resumeWatermark: Duration.zero,
        ),
      );
      // 由独立解码窗口取得基准，绕过直放的环形缓冲、设备分块和排空逻辑。
      final expected = BytesBuilder();
      late final DecodeWindow window;
      window = DecodeWindow((event) {
        final (_, _, count) = event as (int, PcmInput, int);
        expected.add(window.read(window.produced - count, count));
      });
      final reference = Compressed(
        1,
        config,
        (_) => fail('Unexpected output'),
        (_) {},
        window: window,
      );
      try {
        expect(reference.accept(data), isTrue);
        reference.end(0);
        while (!reference.pump(0)) {
          if (window.waiting) {
            window.waiting = false;
          } else {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        }
      } finally {
        reference.close();
      }

      final output = _Output();
      final events = <AudioPlatformEvent>[];
      final session = Compressed(2, config, (_) => output, events.add);
      addTearDown(session.close);
      expect(session.accept(data), isTrue);
      session.end(0);
      var now = 0;
      var lateWake = false;
      while (!session.pump(now)) {
        final delay = session.delay(now);
        expect(delay, isNotNull, reason: 'No wakeup before completion');
        expect(delay, isPositive);
        final late = jitter && now == 8;
        if (late) lateWake = true;
        final step = delay! + (late ? 2 : 0);
        now += step;
        // 样本最长 8 秒。模拟时钟不能在没有新数据时无限空转。
        expect(now, lessThan(18000));
        final pcm = session.pcm;
        if (pcm != null) {
          expect(pcm.free, isNonNegative);
          // 同步解码从零时刻供给。Ogg 原生线程与模拟时钟不同步，
          // 仅核对内容与长度。最后一次查询越过文件末尾也不算欠载。
          if (input is! OggOpusInput && output.bytes.length < expected.length) {
            final due = pcm.frames(Duration(milliseconds: now));
            expect(
              output.bytes.length ~/ pcm.input.bytesPerFrame,
              greaterThanOrEqualTo(due),
              reason: 'at $now ms',
            );
          }
          final elapsed =
              pcm.frames(Duration(milliseconds: step)) *
              pcm.input.bytesPerFrame;
          output.returned = elapsed.clamp(0, pcm.scheduled);
        }
        if (input is OggOpusInput && output.returned == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }
      final pcm = session.pcm!;
      expect(lateWake, jitter);
      session.notify(AudioState.completed);
      final rate = input is OggOpusInput ? 48000 : 24000;
      expect(expected.length, frames * 2);
      expect(
        events.last.position,
        Duration(microseconds: frames * 1000000 ~/ rate),
      );
      expect(events.last.buffered, Duration.zero);
      expect(pcm.played, expected.length);
      expect(pcm.free, pcm.decoded);
      expect(output.bytes.takeBytes(), expected.takeBytes());
    });
  }
  for (final (asset, input, _) in shortFiles) {
    test('refill $asset before the second block drains', () async {
      final output = _Output();
      final session = Compressed(
        1,
        AudioStreamConfig(
          input: input,
          buffers: AudioBufferLimits(
            decodedCapacity: const Duration(milliseconds: 2),
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        ),
        (_) => output,
        (_) {},
      );
      addTearDown(session.close);
      expect(
        session.accept(
          await File('../../example/assets/audio/$asset').readAsBytes(),
        ),
        isTrue,
      );
      session.end(0);
      // Ogg 在线程中解码，首块就绪后再启动模拟时钟。
      while (session.pcm == null) {
        expect(session.pump(0), isFalse);
        if (session.pcm == null) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }
      final pcm = session.pcm!;
      final perMs = pcm.input.sampleRate ~/ 1000 * pcm.input.bytesPerFrame;
      expect(output.bytes.length, 2 * perMs);
      // 首个解码块已有足够数据，只测设备归还到补写之间的时序。
      final tail = Uint8List.fromList(session.block!.sublist(0, 6 * perMs));
      for (var ms = 1; ms <= 6; ms++) {
        expect(session.delay(ms - 1), 1);
        output.returned = perMs;
        expect(session.pump(ms), isFalse);
        expect(pcm.scheduled, 2 * perMs, reason: 'after $ms ms');
      }
      expect(output.bytes.takeBytes().skip(2 * perMs), tail);
      if (input is OggOpusInput) {
        // 单独推进设备回收，模拟解码线程暂未交出下一块的空档。
        output.returned = perMs;
        pcm.pump(7);
        expect(session.ogg!.needsPoll, isTrue);
        expect(session.delay(7), 1);
      }
    });
  }

  test('malformed Ogg input fails before opening the output', () async {
    final session = Compressed(
      1,
      AudioStreamConfig(input: const OggOpusInput()),
      (_) => fail('Unexpected PCM output'),
      (_) {},
    );
    addTearDown(session.close);
    Future<void> decode() async {
      session.accept(Uint8List(128));
      session.end(0);
      while (!session.pump(0)) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    await expectLater(
      decode(),
      throwsA(
        isA<AudioException>().having(
          (error) => error.code,
          'code',
          'malformedInput',
        ),
      ),
    );
  });
}
