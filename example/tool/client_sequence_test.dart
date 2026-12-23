// 在 Flutter 宿主中连接真实序列和桌面工作线程。只替代设备回收。
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../../packages/stream_audio_linux/tool/client_queue.dart' as probe;

const directory = String.fromEnvironment('CLIENT_DIR');

class _Host extends DesktopAudio {
  _Host(SendPort capture)
    : super('linux', (client) {
        probe.lib = DynamicLibrary.open('$directory/client.dylib');
        runWorker(
          client,
          (_) => probe.Converter(aligned: true, capture: capture.send),
          null,
        );
      }, () => true);
}

final class _Sink implements PcmOutput, PcmFreezeCursor {
  int queued = 0, credit = 0, prefix = 0;
  @override
  void submit(Uint8List bytes) {
    expect(bytes.length, lessThanOrEqualTo(882 * 4));
    queued += bytes.length;
  }

  @override
  int collect() {
    final bytes = credit;
    queued -= bytes;
    credit = 0;
    return bytes;
  }

  @override
  int frozenPrefixBytes(int returnedBytes) => prefix;
  @override
  void pause(bool paused) {}
  @override
  void close() => closes++;
  int closes = 0;
}

void main() {
  setUpAll(() {
    probe.lib = DynamicLibrary.open('$directory/client.dylib');
  });
  test('unsupported source formats keep the original device format', () {
    for (final source in [
      PcmInput(sampleRate: 22050, channels: 1),
      PcmInput(sampleRate: 44100, channels: 2),
      PcmInput(sampleRate: 24000, channels: 2),
    ]) {
      final sink = _Sink();
      final output = probe.openOutput(source, AudioBufferLimits(), (pcm) {
        expect(pcm, same(source));
        return sink;
      });
      expect(output, same(sink));
      output.close();
      expect(sink.closes, 1);
    }
  });

  test('mono credit and retained prefix use source bytes', () async {
    final mono = Uint8List.fromList(List.generate(640, (i) => i & 255));
    final stereo = Uint8List.fromList([
      for (var i = 0; i < mono.length; i += 2) ...[
        mono[i],
        mono[i + 1],
        mono[i],
        mono[i + 1],
      ],
    ]);
    final expected = await probe.referenceAudio('$directory/client', stereo);
    final sink = _Sink();
    final source = PcmInput(sampleRate: 48000, channels: 1);
    expect(
      probe.openOutput(
        source,
        AudioBufferLimits(
          decodedCapacity: const Duration(microseconds: 750),
          startupWatermark: Duration.zero,
          resumeWatermark: Duration.zero,
        ),
        (_) => sink,
      ),
      same(sink),
    );
    final first = probe.openOutput(source, AudioBufferLimits(), (pcm) {
      expect([pcm.sampleRate, pcm.channels], [44100, 2]);
      return sink;
    }) as probe.Converter;
    addTearDown(first.close);
    first.submit(mono);
    sink.credit = 100 * 4;
    final credit = first.collect();
    expect(credit, 100 * 160 ~/ 147 * 2);
    sink.prefix = 48 * 4;
    final resume = credit + first.frozenPrefixBytes(credit);
    expect(resume, 148 * 160 ~/ 147 * 2);
    final next = probe.Converter(aligned: true, channels: 1);
    addTearDown(next.close);
    next.restore(first.savePhase()!);
    next.submit(Uint8List.sublistView(mono, resume));
    next.finish();
    expect(next.collect(), mono.length - resume);
    expect(next.audio.toBytes(), Uint8List.sublistView(expected, 148 * 4));
  });

  test(
    '32 kHz conversion starts at 33 frames and credits whole source frames',
    () {
      final source = PcmInput(sampleRate: 32000, channels: 1);
      final sink = _Sink();
      PcmOutput open(int us) => probe.openOutput(
        source,
        AudioBufferLimits(
          decodedCapacity: Duration(microseconds: us),
          startupWatermark: Duration.zero,
          resumeWatermark: Duration.zero,
        ),
        (_) => sink,
      );
      expect(open(1031), same(sink));
      final output = open(1032) as probe.Converter;
      addTearDown(output.close);
      output.submit(Uint8List(32 * 2));
      expect(sink.queued, 0);
      output.submit(Uint8List(2));
      expect(sink.queued, greaterThan(0));
      sink.credit = 4;
      expect(output.collect(), 0);
      sink.prefix = 4;
      expect(output.frozenPrefixBytes(0), 2);
    },
  );

  test(
    '32 kHz restores every phase and bounds large upsampling writes',
    () async {
      const conversion = probe.Conversion.from32;
      final data = Uint8List.fromList(
        List.generate(4096 * 4, (i) => (i * 37 + i ~/ 11) & 255),
      );
      final expected = await probe.referenceAudio(
        '$directory/client',
        data,
        rate: 32000,
      );
      for (final target in [0, 1, 2, ...List.generate(441, (i) => 1323 + i)]) {
        final source = target * 320 ~/ 441;
        final history = probe.PhaseHistory(33, conversion);
        for (int i = 0; i < source + 33; i += 33) {
          history.append(
            Uint8List.sublistView(
              data,
              i * 4,
              (i + 33).clamp(0, source + 33) * 4,
            ),
          );
        }
        final state = history.snapshot(source, target);
        expect(state.$1.length, lessThanOrEqualTo(383 * 4));
        final output = probe.Converter(aligned: true, conversion: conversion);
        try {
          output.restore(state);
          output.submit(Uint8List.sublistView(data, source * 4));
          expect(output.pendingFrames, lessThan(64));
          output.finish();
          expect(output.collect(), data.length - source * 4);
          expect(
            output.audio.toBytes(),
            Uint8List.sublistView(expected, target * 4),
            reason: 'target $target',
          );
        } finally {
          output.close();
        }
      }
    },
  );

  test('32 kHz sustained maximum writes do not grow the filter backlog', () {
    final sink = _Sink();
    final output = probe.Converter(
      aligned: true,
      conversion: probe.Conversion.from32,
      device: sink,
    );
    addTearDown(output.close);
    final block = Uint8List(4096 * 4);
    var credit = 0;
    for (int i = 1; i <= 1024; i++) {
      output.submit(block);
      expect(output.pendingFrames, inInclusiveRange(0, 32));
      sink.credit = sink.queued;
      credit += output.collect();
      expect(i * block.length - credit, inInclusiveRange(0, 32 * 4));
    }
    output.finish();
    sink.credit = sink.queued;
    expect(credit + output.collect(), 1024 * block.length);
    expect(output.emitted, (1024 * 4096 * 441 + 319) ~/ 320);
  });

  test('tiny mirror recovery excludes discarded future samples', () async {
    final data = Uint8List.fromList(
      List.generate(128 * 4, (i) => (i * 41 + 19) & 255),
    );
    final expected = await probe.referenceAudio('$directory/client', data);
    for (final capacity in [19, 36]) {
      for (int target = 0; target <= 80; target++) {
        final source = target * 160 ~/ 147;
        final sink = _Sink();
        final old = probe.Converter(
          aligned: true,
          capacity: capacity,
          device: sink,
        );
        final next = probe.Converter(aligned: true, capacity: capacity);
        try {
          final previous = Uint8List.fromList(data)
            ..fillRange(source * 4, data.length, 0);
          for (int i = 0; i < source + capacity; i++) {
            old.submit(Uint8List.sublistView(previous, i * 4, (i + 1) * 4));
            if (i + 1 - old.returned == capacity && i + 1 < source + capacity) {
              sink.credit = sink.queued.clamp(
                0,
                (target - old.acknowledged) * 4,
              );
              old.collect();
              expect(i + 1 - old.returned, lessThan(capacity));
            }
          }
          sink.prefix = (target - old.acknowledged) * 4;
          expect(sink.prefix, lessThanOrEqualTo(sink.queued));
          final returned = old.returned * 4;
          expect(returned + old.frozenPrefixBytes(returned), source * 4);
          final state = old.savePhase()!;
          expect(state.$1, Uint8List.sublistView(data, 0, source * 4));
          next.restore(state);
          for (int i = source; i < 128; i++) {
            next.submit(Uint8List.sublistView(data, i * 4, (i + 1) * 4));
            next.collect();
            expect(i + 1 - source - next.returned, lessThan(capacity));
          }
          next.finish();
          next.collect();
          expect(next.returned, 128 - source);
          expect(
            next.audio.toBytes(),
            Uint8List.sublistView(expected, target * 4),
            reason: 'capacity $capacity target $target',
          );
        } finally {
          old.close();
          next.close();
        }
      }
    }
  });

  test('failed converter creation releases the opened device once', () {
    final sink = _Sink();
    expect(
      () => probe.openResampled(
        PcmInput(sampleRate: 48000, channels: 2),
        AudioBufferLimits(),
        (_) => sink,
        (_, _, _) => throw StateError('conversion unavailable'),
      ),
      throwsStateError,
    );
    expect(sink.closes, 1);
  });

  test(
    'bounded history restores all 147 phases without replaying warmup',
    () async {
      final data = Uint8List.fromList(
        List.generate(2048 * 4, (i) => (i * 17 + 31) & 255),
      );
      final expected = await probe.referenceAudio('$directory/client', data);
      for (final target in [0, 1, 13, ...List.generate(147, (i) => 1470 + i)]) {
        final source = target * 160 ~/ 147;
        final history = probe.PhaseHistory(37);
        for (int i = 0; i < source + 37; i += 37) {
          history.append(
            Uint8List.sublistView(
              data,
              i * 4,
              (i + 37).clamp(0, source + 37) * 4,
            ),
          );
        }
        final state = history.snapshot(source, target);
        expect(state.$1.length, lessThanOrEqualTo(223 * 4));
        final converter = probe.Converter(aligned: true);
        try {
          converter.restore(state);
          converter.submit(Uint8List.sublistView(data, source * 4));
          converter.finish();
          expect(converter.collect(), data.length - source * 4);
          expect(
            converter.audio.toBytes(),
            Uint8List.sublistView(expected, target * 4),
            reason: 'target $target',
          );
        } finally {
          converter.close();
        }
      }
    },
  );
  test(
    'select output before opening and keep frozen progress out of credit',
    () {
      final source = PcmInput(sampleRate: 48000, channels: 2);
      final rates = <int>[];
      final sink = _Sink();
      PcmOutput open(int capacity) => probe.openOutput(
        source,
        AudioBufferLimits(
          decodedCapacity: Duration(
            microseconds: (capacity * 1000000 + 47999) ~/ 48000,
          ),
          startupWatermark: Duration.zero,
          resumeWatermark: Duration.zero,
        ),
        (pcm) {
          rates.add(pcm.sampleRate);
          return sink;
        },
      );
      for (final capacity in [1, 16, 32, 36]) {
        expect(open(capacity), same(sink));
      }
      open(37).close();
      final converter = open(1920) as probe.Converter;
      addTearDown(converter.close);
      expect(rates, [48000, 48000, 48000, 48000, 44100, 44100]);
      converter.submit(Uint8List(960 * 4));
      converter.submit(Uint8List(960 * 4));
      expect(converter.collect(), 0);
      expect(converter.needsInput, isFalse);
      sink.credit = 146 * 4;
      expect(converter.collect(), 158 * 4);
      sink.prefix = 4;
      expect(converter.frozenPrefixBytes(158 * 4), 2 * 4);
      expect(converter.collect(), 0);
      sink.credit = 4;
      expect(converter.collect(), 2 * 4);
      converter.finish();
      sink.credit = sink.queued - 4;
      expect(converter.collect(), (1918 - 160) * 4);
      sink.credit = 4;
      expect(converter.collect(), 2 * 4);
      expect(converter.returned, 1920);
      expect(converter.audio.length, 0);
    },
  );
  for (final capacity in [37, 1920]) {
    for (final sizes in [
      [1],
      [1, 1],
      [1151, 2305],
    ]) {
      test('continuous conversion for $sizes at capacity $capacity', () async {
        final original = StreamAudioPlatform.instance;
        final capture = ReceivePort();
        StreamAudioPlatform.instance = _Host(capture.sendPort);
        addTearDown(() {
          StreamAudioPlatform.instance = original;
          capture.close();
        });
        final output = <Uint8List>[];
        capture.cast<Uint8List>().listen(output.add);
        final sequence = await AudioSequence.create(
          buffers: AudioBufferLimits(
            decodedCapacity: Duration(
              microseconds: (capacity * 1000000 + 47999) ~/ 48000,
            ),
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        );
        addTearDown(sequence.dispose);
        final input = PcmInput(sampleRate: 48000, channels: 2);
        final streams = <SequenceStream>[];
        final data = Uint8List.fromList(
          List.generate(
            sizes.reduce((a, b) => a + b) * 4,
            (i) => (i * 17 + 31) & 255,
          ),
        );
        var start = 0;
        for (var i = 0; i < sizes.length; i++) {
          streams.add(await sequence.openStream(input));
          final end = start + sizes[i] * 4;
          await streams[i].write(Uint8List.sublistView(data, start, end));
          await streams[i].endInput();
          start = end;
        }
        for (final item in streams) {
          final result = await item.done;
          expect(
            result.outcome,
            AudioOutcome.completed,
            reason: result.error.toString(),
          );
        }
        await sequence.dispose();
        final expected = await probe.referenceAudio('$directory/client', data);
        expect(output, hasLength(1));
        expect(output.single, expected);
      });
    }
  }
}
