import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final kind in ['continuous', 'jitter']) {
    testWidgets('captured MiMo PCM $kind drains and recovers', (_) async {
      final base = 'assets/fixtures/mimo/$kind';
      final manifest = jsonDecode(
        await rootBundle.loadString('$base/manifest.json'),
      ) as Map<String, dynamic>;
      expect(manifest['format'], 'pcm');
      expect(manifest['sampleRateHz'], 24000);
      expect(manifest['channels'], 1);
      expect(manifest['bitsPerSample'], 16);
      expect(manifest['encoding'], 'signedInt');
      final entries = (manifest['chunks'] as List).cast<Map<String, dynamic>>();
      final chunks = [
        for (final entry in entries)
          (await rootBundle.load('$base/${entry['file']}')).buffer
              .asUint8List(),
      ];
      expect(chunks.fold<int>(0, (n, b) => n + b.length), 130560);
      expect(entries.first['arrivalOffsetMs'], 0);

      final player = await StreamAudioPlayer.create();
      StreamSubscription<AudioSnapshot>? subscription;
      try {
        final stream = await player.start(
          AudioStreamConfig(
            input: PcmInput(
              sampleRate: manifest['sampleRateHz'] as int,
              channels: manifest['channels'] as int,
            ),
          ),
        );
        final snapshots = <AudioSnapshot>[];
        subscription = stream.snapshots.listen(snapshots.add);
        final watch = Stopwatch()..start();
        for (var i = 0; i < chunks.length; i++) {
          final target = entries[i]['arrivalOffsetMs'] as int;
          if (i > 0) {
            expect(
              target,
              greaterThanOrEqualTo(entries[i - 1]['arrivalOffsetMs']),
            );
          }
          final delay = target - watch.elapsedMilliseconds;
          if (delay > 0) {
            await Future<void>.delayed(Duration(milliseconds: delay));
          }
          // Sequential writes preserve the player's bounded backpressure.
          await stream.write(chunks[i]).timeout(const Duration(seconds: 5));
        }
        await stream.endInput();
        final result = await stream.done.timeout(const Duration(seconds: 15));
        expect(result.outcome, AudioOutcome.completed);
        expect(result.error, isNull);
        expect(stream.snapshot.position.inMicroseconds, 2720000);
        expect(stream.snapshot.buffered, Duration.zero);
        expect(snapshots.where((s) => s.error != null), isEmpty);
        // Ignore initial buffering: require a real underrun after playback began.
        final firstPlaying = snapshots.indexWhere(
          (s) => s.state == AudioState.playing,
        );
        expect(firstPlaying, greaterThanOrEqualTo(0));
        final later = snapshots.skip(firstPlaying + 1).toList();
        final underrun = later.indexWhere(
          (s) => s.state == AudioState.buffering,
        );
        if (kind == 'jitter') {
          expect(underrun, greaterThanOrEqualTo(0));
          expect(
            later.skip(underrun + 1).any((s) => s.state == AudioState.playing),
            isTrue,
          );
        } else {
          expect(underrun, -1);
        }
      } finally {
        await subscription?.cancel();
        await player.dispose();
      }
    });
  }
}
