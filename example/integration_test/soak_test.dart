import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'reliability_test.dart' as reliability;
import 'aac_packets_test.dart' show splitAdts;

const soakBatches = int.fromEnvironment('SOAK_BATCHES', defaultValue: 800);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'real secondary engine detach cancels paused native writers',
    (_) async {
      const harness = MethodChannel('dev.streamaudio/example-reliability');
      final adts = (await rootBundle.load('assets/audio/tone.aac')).buffer
          .asUint8List();
      for (var i = 0; i < 10; i++) {
        for (final kind in ['pcm', 'adts']) {
          final result = await harness
              .invokeMapMethod<String, dynamic>('detach', {
                'kind': kind,
                'bytes': kind == 'pcm' ? Uint8List(8192) : adts,
              })
              .timeout(const Duration(seconds: 10));
          expect(result!['cancelled'], true);
          expect(result['after'], lessThanOrEqualTo(result['before'] as int));
          // ignore: avoid_print
          print('engine detach $i $kind: $result');
        }
      }
    },
    skip: !Platform.isAndroid,
    timeout: const Timeout(Duration(minutes: 3)),
  );
  reliability.main();
  testWidgets('AAC continuous $soakBatches-batch bounded stream drains', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    final bytes = (await rootBundle.load('assets/audio/tone.aac')).buffer
        .asUint8List();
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
      for (var i = 0; i < soakBatches; i++) {
        await stream.write(bytes).timeout(const Duration(seconds: 5));
        expect(
          stream.snapshot.buffered.inMicroseconds,
          lessThanOrEqualTo(500000),
        );
        if (i % 100 == 0) {
          // ignore: avoid_print
          print(
            'soak batch=$i position=${stream.snapshot.position} buffered=${stream.snapshot.buffered}',
          );
        }
      }
      await stream.endInput();
      expect(
        (await stream.done.timeout(const Duration(seconds: 15))).outcome,
        AudioOutcome.completed,
      );
      expect(
        stream.snapshot.position.inMicroseconds,
        soakBatches * splitAdts(bytes).length * 1024 * 1000000 ~/ 24000,
      );
    } finally {
      await player.dispose();
    }
  }, timeout: Timeout(Duration(milliseconds: soakBatches * 384 + 180000)));
}
