import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'support/captured_pcm_fixture.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final kind in ['continuous', 'jitter', 'long_continuous']) {
    testWidgets('captured MiMo PCM $kind drains and recovers', (_) async {
      await verifyCapturedPcm(
        provider: 'mimo',
        kind: kind,
        expectedBytes: kind == 'long_continuous' ? 2396160 : 130560,
        expectedChunks: kind == 'long_continuous' ? 156 : 8,
        expectUnderrun: kind == 'jitter',
        verifyBackpressure: kind == 'long_continuous',
      );
    });
  }

  testWidgets('MiMo derived prefix recovers from three supply gaps', (_) async {
    const base = 'assets/fixtures/mimo/long_continuous';
    final manifest = jsonDecode(
      await rootBundle.loadString('$base/manifest.json'),
    ) as Map<String, dynamic>;
    final entries = (manifest['chunks'] as List).take(24);
    final chunks = [
      for (final entry in entries)
        (await rootBundle.load('$base/${entry['file']}')).buffer.asUint8List(),
    ];
    final player = await StreamAudioPlayer.create();
    StreamSubscription<AudioSnapshot>? subscription;
    try {
      final stream = await player.start(
        AudioStreamConfig(
          input: PcmInput(sampleRate: 24000, channels: 1),
          buffers: AudioBufferLimits(
            maxWriteBytes: 23040,
            inputCapacityBytes: 23040,
            decodedCapacity: const Duration(milliseconds: 100),
            resumeWatermark: const Duration(milliseconds: 80),
          ),
        ),
      );
      var playing = false;
      var underruns = 0;
      var recoveries = 0;
      var waitingForRecovery = false;
      subscription = stream.snapshots.listen((s) {
        if (s.state == AudioState.playing) {
          playing = true;
          if (waitingForRecovery) {
            recoveries++;
            waitingForRecovery = false;
          }
        } else if (s.state == AudioState.buffering &&
            playing &&
            !waitingForRecovery) {
          underruns++;
          waitingForRecovery = true;
        }
      });
      for (var i = 0; i < chunks.length; i++) {
        if (i == 6 || i == 12 || i == 18) {
          // Derived timing, deliberately longer than the 580 ms queue budget.
          await Future<void>.delayed(const Duration(milliseconds: 1000));
        }
        await stream.write(chunks[i]).timeout(const Duration(seconds: 5));
      }
      await stream.endInput();
      expect(
        (await stream.done.timeout(const Duration(seconds: 10))).outcome,
        AudioOutcome.completed,
      );
      expect(underruns, 3);
      expect(recoveries, 3);
      expect(
        stream.snapshot.position.inMicroseconds,
        chunks.fold<int>(0, (n, b) => n + b.length) ~/ 2 * 1000000 ~/ 24000,
      );
      expect(stream.snapshot.buffered, Duration.zero);
    } finally {
      await subscription?.cancel();
      await player.dispose();
    }
  });

  testWidgets('MiMo derived truncated frame fails then short tail drains', (
    _,
  ) async {
    final bytes = (await rootBundle.load(
      'assets/fixtures/mimo/long_continuous/000.bin',
    )).buffer.asUint8List();
    final player = await StreamAudioPlayer.create();
    try {
      final bad = await player.start(
        AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
      );
      await bad.write(Uint8List.sublistView(bytes, 0, bytes.length - 1));
      await expectLater(
        bad.endInput(),
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'truncatedInput'),
        ),
      );
      final failure = await bad.done.timeout(const Duration(seconds: 5));
      expect(failure.outcome, AudioOutcome.failed);
      expect(failure.error?.code, 'truncatedInput');
      final next = await player.start(
        AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
      );
      // 1 ms is below the startup watermark; EOF must still drain it.
      await next.write(Uint8List.sublistView(bytes, 0, 48));
      await next.endInput();
      expect(
        (await next.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
      expect(next.snapshot.position.inMicroseconds, 1000);
      expect(next.snapshot.buffered, Duration.zero);
    } finally {
      await player.dispose();
    }
  });
}
