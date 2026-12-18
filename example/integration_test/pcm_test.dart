import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'package:stream_audio_example/fixtures/pcm_tone.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  Future<AudioResult> done(AudioStream s) =>
      s.done.timeout(const Duration(seconds: 15));

  testWidgets('PCM arbitrary chunks drain exact mono and stereo frame counts', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      for (final channels in [1, 2]) {
        final s = await player.start(
          AudioStreamConfig(
            input: PcmInput(sampleRate: 24000, channels: channels),
          ),
        );
        final data = pcmTone(channels: channels, frames: 7200);
        final rng = Random(42);
        var offset = 0;
        while (offset < data.length) {
          final n = min(
            data.length - offset,
            offset < 20 ? 1 : rng.nextInt(777) + 1,
          );
          await s.write(Uint8List.sublistView(data, offset, offset + n));
          offset += n;
        }
        await s.endInput();
        expect((await done(s)).outcome, AudioOutcome.completed);
        expect(s.snapshot.position.inMicroseconds, 300000);
        expect(s.snapshot.buffered, Duration.zero);
      }
    } finally {
      await player.dispose();
    }
  });

  testWidgets('empty paused EOF and short paused tail preserve intent', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      var s = await player.start(
        AudioStreamConfig(
          input: PcmInput(sampleRate: 24000, channels: 1),
          startPaused: true,
        ),
      );
      await s.endInput();
      expect((await done(s)).outcome, AudioOutcome.completed);
      s = await player.start(
        AudioStreamConfig(
          input: PcmInput(sampleRate: 24000, channels: 1),
          startPaused: true,
        ),
      );
      await s.write(pcmTone(frames: 24));
      await s.endInput();
      var completed = false;
      unawaited(
        s.done.then((_) {
          completed = true;
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(completed, false);
      expect(s.snapshot.state, AudioState.paused);
      await s.resume();
      expect((await done(s)).outcome, AudioOutcome.completed);
      expect(s.snapshot.position.inMicroseconds, 1000);
    } finally {
      await player.dispose();
    }
  });

  testWidgets('truncated stereo frame fails and next generation works', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      final s = await player.start(
        AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 2)),
      );
      await s.write(Uint8List(3));
      await expectLater(
        s.endInput(),
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'truncatedInput'),
        ),
      );
      expect((await done(s)).outcome, AudioOutcome.failed);
      final next = await player.start(
        AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
      );
      await next.endInput();
      expect((await done(next)).outcome, AudioOutcome.completed);
    } finally {
      await player.dispose();
    }
  });

  testWidgets('paused full queue write cancels on stop and dispose', (_) async {
    for (final dispose in [false, true]) {
      final player = await StreamAudioPlayer.create();
      try {
        final s = await player.start(
          AudioStreamConfig(
            input: PcmInput(sampleRate: 24000, channels: 1),
            startPaused: true,
            buffers: AudioBufferLimits(
              maxWriteBytes: 4800,
              inputCapacityBytes: 4800,
              decodedCapacity: const Duration(milliseconds: 100),
              resumeWatermark: const Duration(milliseconds: 80),
            ),
          ),
        );
        await s.write(Uint8List(4800));
        await s.write(Uint8List(4800));
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(s.snapshot.state, AudioState.paused);
        expect(s.snapshot.position, Duration.zero);
        expect(s.snapshot.buffered.inMilliseconds, 200);
        var settled = false;
        final pending = s.write(Uint8List(4800));
        final check =
            expectLater(
              pending,
              throwsA(
                isA<AudioException>().having(
                  (e) => e.code,
                  'code',
                  'cancelled',
                ),
              ),
            ).then((_) {
              settled = true;
            });
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(settled, false);
        if (dispose) {
          await player.dispose();
        } else {
          await s.stop();
        }
        await check.timeout(const Duration(seconds: 3));
        expect((await done(s)).outcome, AudioOutcome.stopped);
      } finally {
        await player.dispose();
      }
    }
  });

  testWidgets(
    'underflow recovers after long input gap and players remain independent',
    (_) async {
      final a = await StreamAudioPlayer.create(),
          b = await StreamAudioPlayer.create();
      try {
        final s = await a.start(
          AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
        );
        await s.write(pcmTone(frames: 4800));
        await Future<void>.delayed(const Duration(milliseconds: 650));
        expect(s.snapshot.state, AudioState.buffering);
        final other = await b.start(
          AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
        );
        await other.write(pcmTone(frames: 2400));
        await other.endInput();
        await s.write(pcmTone(frames: 4800));
        await s.endInput();
        expect((await done(other)).outcome, AudioOutcome.completed);
        expect((await done(s)).outcome, AudioOutcome.completed);
        expect(s.snapshot.position.inMicroseconds, 400000);
      } finally {
        await a.dispose();
        await b.dispose();
      }
    },
  );
  testWidgets('capacity-sized writes after a split frame never deadlock', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      final s = await player.start(
        AudioStreamConfig(
          input: PcmInput(sampleRate: 24000, channels: 2),
          buffers: AudioBufferLimits(
            maxWriteBytes: 481,
            inputCapacityBytes: 481,
          ),
        ),
      );
      final data = pcmTone(channels: 2, frames: 6000);
      await s.write(Uint8List.sublistView(data, 0, 1));
      for (var offset = 1; offset < data.length;) {
        final end = min(data.length, offset + 481);
        await s
            .write(Uint8List.sublistView(data, offset, end))
            .timeout(const Duration(seconds: 3));
        offset = end;
      }
      await s.endInput();
      expect((await done(s)).outcome, AudioOutcome.completed);
      expect(s.snapshot.position.inMicroseconds, 250000);
    } finally {
      await player.dispose();
    }
  });

  testWidgets('EOF after underflow drains without adding silence to position', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      final s = await player.start(
        AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
      );
      final empty = s.snapshots.firstWhere(
        (snapshot) =>
            snapshot.state == AudioState.buffering &&
            snapshot.position == const Duration(milliseconds: 200),
      );
      await s.write(Uint8List(4800 * 2));
      await empty.timeout(const Duration(seconds: 3));
      await s.endInput();
      expect((await done(s)).outcome, AudioOutcome.completed);
      expect(s.snapshot.position.inMicroseconds, 200000);
      expect(s.snapshot.buffered, Duration.zero);
    } finally {
      await player.dispose();
    }
  });

  testWidgets('rapid stop and restart isolate old callbacks', (_) async {
    final player = await StreamAudioPlayer.create();
    try {
      for (var i = 0; i < 10; i++) {
        final old = await player.start(
          AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
        );
        await old.write(pcmTone(frames: 2400));
        await old.stop();
        final next = await player.start(
          AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
        );
        await old.stop();
        await next.write(pcmTone(frames: 24));
        await next.endInput();
        expect((await done(next)).outcome, AudioOutcome.completed);
        expect(next.snapshot.position.inMicroseconds, 1000);
      }
    } finally {
      await player.dispose();
    }
  });
}
