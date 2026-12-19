import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'aac_packets_test.dart' show splitAdts;

Future<Uint8List> _load(String file) async =>
    (await rootBundle.load('assets/audio/$file')).buffer.asUint8List();

Future<Duration> _finish(AudioStream s) async {
  await s.endInput();
  final result = await s.done.timeout(const Duration(seconds: 10));
  expect(
    result.outcome,
    AudioOutcome.completed,
    reason: result.error?.toString(),
  );
  expect(s.snapshot.buffered, Duration.zero);
  return s.snapshot.position;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Desktop exposes system MP3 and AAC routes', (_) async {
    final caps = await StreamAudioPlayer.capabilities();
    expect(caps.platform, Platform.operatingSystem);
    expect(caps.inputs, containsAll(['pcm', 'mp3', 'adts', 'aacPackets']));
    expect(caps.systemDecoders, containsAll(['mp3', 'aac']));
  });
  for (final stereo in [false, true]) {
    for (final aac in [false, true]) {
      final file = 'tone${stereo ? "_stereo" : ""}.${aac ? "aac" : "mp3"}';
      testWidgets(
        '$file streams before EOF, recovers and drains across chunk sizes',
        (_) async {
          final data = await _load(file);
          final player = await StreamAudioPlayer.create();
          try {
            final input = aac ? const AdtsInput() : const Mp3Input();
            final whole = await player.start(AudioStreamConfig(input: input));
            await whole.write(data);
            final duration = await _finish(whole);
            expect(duration.inMilliseconds, greaterThanOrEqualTo(300));
            final s = await player.start(AudioStreamConfig(input: input));
            final gap = s.snapshots.firstWhere(
              (e) =>
                  e.state == AudioState.buffering && e.position > Duration.zero,
            );
            final half = data.length ~/ 2;
            for (var i = 0; i < half;) {
              final end = min(half, i + (i < 64 ? 1 : 73));
              await s.write(Uint8List.sublistView(data, i, end));
              i = end;
            }
            await gap.timeout(const Duration(seconds: 5));
            expect(s.snapshot.inputClosed, false);
            final recovered = s.snapshots.firstWhere(
              (e) => e.state == AudioState.playing,
            );
            await s.write(Uint8List.sublistView(data, half));
            await recovered.timeout(const Duration(seconds: 5));
            expect(await _finish(s), duration);
            if (aac) {
              final packets = splitAdts(data);
              final rate = stereo ? 48000 : 24000;
              expect(
                duration.inMicroseconds,
                packets.length * 1024 * 1000000 ~/ rate,
              );
              final raw = await player.start(
                AudioStreamConfig(
                  input: AacPacketInput(
                    audioSpecificConfig: Uint8List.fromList(
                      stereo ? [0x11, 0x90] : [0x13, 8],
                    ),
                  ),
                  startPaused: true,
                ),
              );
              for (var i = 0; i < packets.length; i += 3) {
                await raw.writePackets(
                  packets.sublist(i, min(i + 3, packets.length)),
                );
              }
              await raw.endInput();
              expect(raw.snapshot.position, Duration.zero);
              await raw.resume();
              expect(await _finish(raw), duration);
            }
          } finally {
            await player.dispose();
          }
        },
      );
    }
  }
  testWidgets('truncated frame fails then same player supports empty EOF', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      for (final aac in [true, false]) {
        final bytes = await _load(aac ? 'tone.aac' : 'tone.mp3');
        final config = AudioStreamConfig(
          input: aac ? const AdtsInput() : const Mp3Input(),
          startPaused: true,
        );
        final s = await player.start(config);
        await s.write(Uint8List.sublistView(bytes, 0, bytes.length - 1));
        await s.endInput();
        expect(
          (await s.done.timeout(const Duration(seconds: 5))).error?.code,
          'truncatedInput',
        );
        expect(await _finish(await player.start(config)), Duration.zero);
      }
    } finally {
      await player.dispose();
    }
  });
  testWidgets('capacity-sized writes crossing AAC frames drain a long input', (
    _,
  ) async {
    final data = await _load('tone.aac');
    final bytes = Uint8List.fromList([for (var i = 0; i < 7; i++) ...data]);
    final player = await StreamAudioPlayer.create();
    try {
      final s = await player.start(
        AudioStreamConfig(
          input: const AdtsInput(),
          buffers: AudioBufferLimits(
            inputCapacityBytes: 8192,
            maxWriteBytes: 8192,
            decodedCapacity: const Duration(milliseconds: 80),
            resumeWatermark: const Duration(milliseconds: 80),
          ),
        ),
      );
      for (var i = 0; i < bytes.length;) {
        final end = min(bytes.length, i + (i == 0 ? 1 : 8192));
        await s
            .write(Uint8List.sublistView(bytes, i, end))
            .timeout(const Duration(seconds: 5));
        i = end;
      }
      expect(
        (await _finish(s)).inMicroseconds,
        7 * splitAdts(data).length * 1024 * 1000000 ~/ 24000,
      );
    } finally {
      await player.dispose();
    }
  });
  testWidgets('paused decoder bounds PCM and cancels blocked batch', (_) async {
    final data = await _load('tone.aac');
    final player = await StreamAudioPlayer.create();
    try {
      final s = await player.start(
        AudioStreamConfig(
          input: const AdtsInput(),
          startPaused: true,
          buffers: AudioBufferLimits(
            inputCapacityBytes: 8192,
            maxWriteBytes: 8192,
            decodedCapacity: const Duration(milliseconds: 40),
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        ),
      );
      await s.write(data);
      await s.write(data);
      await s.write(data);
      var finished = false;
      final blocked = s.write(data).whenComplete(() {
        finished = true;
      });
      final check = expectLater(
        blocked,
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'cancelled'),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(finished, isFalse);
      expect(s.snapshot.buffered.inMilliseconds, 40);
      await s.stop();
      await check;
    } finally {
      await player.dispose();
    }
  });
}
