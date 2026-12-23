import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../../packages/stream_audio_linux/tool/client_queue.dart' as probe;

// 第一代只播放指定数量的目标帧，重开后正常回收其余数据。
final class _Sink implements PcmOutput, PcmFreezeCursor {
  _Sink(this.capture, this.frames);
  final SendPort capture;
  final int? frames;
  final audio = BytesBuilder();
  int pending = 0;

  @override
  void submit(Uint8List bytes) {
    audio.add(bytes);
    pending += bytes.length;
  }

  @override
  int collect() {
    if (frames != null) return 0;
    final count = pending;
    pending = 0;
    return count;
  }

  @override
  int frozenPrefixBytes(int returnedBytes) => frames! * 4;
  @override
  void pause(bool paused) {}
  @override
  void close() => capture.send(audio.takeBytes());
}

final class _Host extends DesktopAudio {
  _Host(String library, SendPort capture, int frames)
    : super('linux', (client) {
        probe.lib = DynamicLibrary.open(library);
        var first = true;
        runWorker(client, (input) {
          final sink = _Sink(capture, first ? frames : null);
          first = false;
          return probe.openOutput(input, AudioBufferLimits(), (_) => sink);
        }, null);
      }, () => true);
}

void main() {
  final library = Platform.environment['CLIENT_LIB']!;
  probe.lib = DynamicLibrary.open(library);
  for (final (conversion, sourceFrames) in [
    (probe.Conversion.from32, 640),
    (probe.Conversion.from32, 641),
    (probe.Conversion.from48, 641),
  ]) {
    final pcm = PcmInput(sampleRate: conversion.rate, channels: 1);
    final data = Uint8List.fromList(
      List.generate(sourceFrames * 2, (i) => i % 251),
    );
    Uint8List convert(Uint8List bytes) {
      final reference = probe.Converter(
        aligned: true,
        conversion: conversion,
        channels: 1,
      );
      reference.submit(bytes);
      reference.finish();
      final expected = reference.audio.takeBytes();
      reference.close();
      return expected;
    }

    final single = convert(data);
    final pair = convert(Uint8List.fromList([...data, ...data]));

    // 32 kHz 的 640 帧输入在输出 882 和 883 帧时都落在第一段末尾。
    final boundary = conversion.duration(sourceFrames);
    for (final (frames, removed) in [
      (0, 'successor'),
      (1, 'successor'),
      (2, 'successor'),
      (1, 'head'),
      (boundary, 'head'),
      (boundary, 'third'),
      (boundary + 1, 'third'),
      (boundary + 2, 'third'),
    ]) {
      final third = removed == 'third';
      final removeHead = removed == 'head';
      final expected = third ? pair : single;
      test(
        '${conversion.rate} Hz $sourceFrames frames: withdraw $removed after $frames output frames',
        () async {
          expect(conversion.consumed(boundary), sourceFrames);
          final original = StreamAudioPlatform.instance;
          final capture = ReceivePort();
          addTearDown(() {
            StreamAudioPlatform.instance = original;
            capture.close();
          });
          final outputs = capture.cast<Uint8List>().take(2).toList();
          StreamAudioPlatform.instance = _Host(
            library,
            capture.sendPort,
            frames,
          );
          final sequence = await AudioSequence.create(prefetchThirdPcm: third);
          addTearDown(sequence.dispose);
          final head = await sequence.openStream(pcm);
          await head.write(data);
          await head.endInput();
          final tail = await sequence.openStream(pcm);
          await tail.write(data);
          await tail.endInput();
          if (third) {
            final last = await sequence.openStream(pcm);
            await last.write(Uint8List(data.length));
            await last.endInput();
            await last.stop();
            expect((await tail.done).outcome, AudioOutcome.completed);
          } else {
            await (removeHead ? head : tail).stop();
          }
          final survivor = removeHead ? tail : head;
          expect((await survivor.done).outcome, AudioOutcome.completed);
          final [first, second] = await outputs;
          expect(first.length, greaterThanOrEqualTo(frames * 4));
          if (removeHead) {
            expect(second, expected);
            return;
          }
          expect(second.length + frames * 4, expected.length);
          final actual = [...first.take(frames * 4), ...second];
          for (var i = 0; i < expected.length; i++) {
            if (actual[i] != expected[i]) {
              fail('Mismatch at byte $i: ${actual[i]} vs ${expected[i]}');
            }
          }
        },
      );
    }
  }
}
