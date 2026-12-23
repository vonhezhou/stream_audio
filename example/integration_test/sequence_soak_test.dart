import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'support/sequence_probe.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('PCM rendered before seal still accepts an immediate successor', (
    _,
  ) async {
    final probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    addTearDown(() => StreamAudioPlatform.instance = probe.backend);
    final sequence = await AudioSequence.create();
    addTearDown(sequence.dispose);
    final pcm = PcmInput(sampleRate: 24000, channels: 1);
    final first = await sequence.openStream(pcm);
    final empty = first.snapshots.firstWhere(
      (s) =>
          s.position == const Duration(milliseconds: 200) &&
          s.buffered == Duration.zero,
    );
    await first.write(Uint8List(9600));
    await empty.timeout(const Duration(seconds: 5));
    await first.endInput();
    final second = await sequence.openStream(pcm);
    await second.write(Uint8List(9600));
    await second.endInput();
    for (final stream in [first, second]) {
      expect(
        (await stream.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
      expect(stream.snapshot!.position, const Duration(milliseconds: 200));
    }
    expect(probe.output.openCount, 1);
    expect(probe.output.markCount, 2);
  });

  testWidgets('alternating MP3 and ADTS retain one device across 64 requests', (
    _,
  ) async {
    final files = [
      (const Mp3Input(), await rootBundle.load('assets/audio/tone.mp3')),
      (const AdtsInput(), await rootBundle.load('assets/audio/tone.aac')),
    ];
    final probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    addTearDown(() => StreamAudioPlatform.instance = probe.backend);
    final sequence = await AudioSequence.create();
    addTearDown(sequence.dispose);

    // 只保留两段句柄，防止采样工具自己持有整条播放历史。
    final pending = <SequenceStream>[];
    final durations = <Type, Duration>{};
    var completed = 0;
    Future<void> collect() async {
      final stream = pending.removeAt(0);
      final result = await stream.done.timeout(const Duration(seconds: 5));
      expect(
        result.outcome,
        AudioOutcome.completed,
        reason: result.error.toString(),
      );
      final position = stream.snapshot!.position;
      expect(position.inMilliseconds, greaterThan(250));
      expect(
        position,
        durations.putIfAbsent(stream.input.runtimeType, () => position),
      );
      if (++completed % 16 == 0) {
        // ignore: avoid_print
        print(
          'SEQUENCE_RSS completed=$completed bytes=${ProcessInfo.currentRss} outputs=${probe.output.opened.length}',
        );
      }
    }

    for (var index = 0; index < 64; index++) {
      if (pending.length == 2) await collect();
      final (format, data) = files[index % files.length];
      final stream = await sequence.openStream(format);
      pending.add(stream);
      await stream.write(Uint8List.sublistView(data));
      await stream.endInput();
    }
    while (pending.isNotEmpty) {
      await collect();
    }
    expect(probe.output.opened, [1]);
    expect(probe.output.marked, List.filled(64, 1));
    expect(sequence.currentStream, isNull);
  });
}
