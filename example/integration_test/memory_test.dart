import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'aac_packets_test.dart' show splitAdts;

const batches = int.fromEnvironment('MEMORY_BATCHES', defaultValue: 2400);
const idleSeconds = int.fromEnvironment(
  'MEMORY_IDLE_SECONDS',
  defaultValue: 60,
);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'AAC memory comparison across two disposed players',
    (_) async {
      const harness = MethodChannel('dev.streamaudio/example-reliability');
      final samples = <Map<String, dynamic>>[];
      binding.reportData = {'samples': samples};
      final mode = kProfileMode
          ? 'profile'
          : (kReleaseMode ? 'release' : 'debug');

      Future<int> sample(String phase) async {
        final resources = (await harness.invokeMapMethod<String, dynamic>(
          'resources',
        ))!;
        final data = <String, dynamic>{
          'time': DateTime.now().toUtc().toIso8601String(),
          'mode': mode,
          'phase': phase,
          ...resources,
        };
        samples.add(data);
        // ignore: avoid_print
        print('MEMORY ${jsonEncode(data)}');
        return resources['workers'] as int;
      }

      final bytes = (await rootBundle.load('assets/audio/tone.aac')).buffer
          .asUint8List();
      final expectedUs =
          batches * splitAdts(bytes).length * 1024 * 1000000 ~/ 24000;
      final baseline = await sample('baseline');
      await Future<void>.delayed(const Duration(seconds: idleSeconds));
      await sample('baseline-idle');

      for (var round = 0; round < 2; round++) {
        final player = await StreamAudioPlayer.create();
        try {
          final stream = await player.start(
            AudioStreamConfig(
              input: const AdtsInput(),
              buffers: AudioBufferLimits(
                maxWriteBytes: 8192,
                inputCapacityBytes: 8192,
              ),
            ),
          );
          for (var i = 0; i < batches; i++) {
            await stream.write(bytes).timeout(const Duration(seconds: 5));
            expect(
              stream.snapshot.buffered.inMicroseconds,
              lessThanOrEqualTo(500000),
            );
            if (i % 100 == 0) await sample('round-$round-batch-$i');
          }
          if (round == 0) {
            await stream.endInput();
            expect(
              (await stream.done.timeout(const Duration(seconds: 15))).outcome,
              AudioOutcome.completed,
            );
            expect(stream.snapshot.position.inMicroseconds, expectedUs);
          } else {
            // Also inspect explicit stop, without an EOF/drain prerequisite.
            await stream.stop().timeout(const Duration(seconds: 5));
            expect((await stream.done).outcome, AudioOutcome.stopped);
          }
          await sample('round-$round-ended');
        } finally {
          await player.dispose().timeout(const Duration(seconds: 5));
        }
        expect(
          await sample('round-$round-disposed'),
          lessThanOrEqualTo(baseline),
        );
        await Future<void>.delayed(const Duration(seconds: idleSeconds));
        expect(await sample('round-$round-idle'), lessThanOrEqualTo(baseline));
        // Java collection is a separate observation, not a claim of Dart/native GC.
        await harness.invokeMethod<void>('collectJava');
        await Future<void>.delayed(const Duration(seconds: 2));
        await sample('round-$round-after-java-gc');
      }
    },
    timeout: Timeout(
      Duration(milliseconds: batches * 768 + idleSeconds * 3000 + 180000),
    ),
  );
}
