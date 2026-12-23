import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'aac_packets_test.dart' show splitAdts;
import 'compressed_test.dart' show decode;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    testWidgets('paused AAC drains without polling an exhausted codec', (
      _,
    ) async {
      final player = await StreamAudioPlayer.create();
      addTearDown(player.dispose);
      final stream = await player.start(
        AudioStreamConfig(
          input: AacPacketInput(
            audioSpecificConfig: Uint8List.fromList([0x13, 0x08]),
          ),
          startPaused: true,
        ),
      );
      final packets = splitAdts(
        (await rootBundle.load('assets/audio/tone.aac')).buffer.asUint8List(),
      );
      for (var i = 0; i < packets.length; i += 3) {
        await stream.writePackets(
          packets.sublist(i, (i + 3).clamp(0, packets.length)),
        );
      }
      await stream.endInput();
      const harness = MethodChannel('dev.streamaudio/example-reliability');
      final timer = Stopwatch()..start();
      while (await harness.invokeMethod<bool>('retireDrainedAac') != true) {
        if (timer.elapsed > const Duration(seconds: 5)) {
          fail('AAC did not drain while paused');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(stream.snapshot.position, Duration.zero);
      await stream.resume();
      final result = await stream.done.timeout(const Duration(seconds: 15));
      expect(result.outcome, AudioOutcome.completed, reason: '${result.error}');
      expect(stream.snapshot.position, const Duration(milliseconds: 384));
    });
  }
  testWidgets('60 sequential AAC streams drain exact content', (_) async {
    final data = (await rootBundle.load('assets/audio/tone.aac')).buffer
        .asUint8List();
    final packets = splitAdts(data);
    final baseline = await decode('adts', data, 0);
    for (var i = 0; i < 60; i++) {
      final actual = await decode(
        'aacPackets',
        Uint8List(0),
        3,
        asc: Uint8List.fromList([0x13, 0x08]),
        packets: packets,
      );
      expect(actual['state'], 'completed');
      expect(actual['decodedFrames'], baseline['decodedFrames']);
      expect(actual['pcmHash'], baseline['pcmHash']);
      expect(actual['positionUs'], baseline['positionUs']);
      // ignore: avoid_print
      print('AAC drain iteration=$i passed');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
  testWidgets(
    'two players sustain bounded input and independent cancellation',
    (_) async {
      final a = await StreamAudioPlayer.create(),
          b = await StreamAudioPlayer.create();
      final data = (await rootBundle.load('assets/audio/tone.aac')).buffer
          .asUint8List();
      try {
        final paused = await a.start(
          AudioStreamConfig(
            input: const AdtsInput(),
            startPaused: true,
            buffers: AudioBufferLimits(
              maxWriteBytes: 8192,
              inputCapacityBytes: 8192,
            ),
          ),
        );
        final filling = () async {
          try {
            for (var i = 0; i < 1000; i++) {
              await paused.write(data);
            }
          } on AudioException catch (e) {
            expect(e.code, 'cancelled');
          }
        }();
        final playing = await b.start(
          AudioStreamConfig(
            input: const AdtsInput(),
            buffers: AudioBufferLimits(
              maxWriteBytes: 8192,
              inputCapacityBytes: 8192,
            ),
          ),
        );
        for (var i = 0; i < 80; i++) {
          await playing.write(data).timeout(const Duration(seconds: 5));
          expect(
            playing.snapshot.buffered.inMicroseconds,
            lessThanOrEqualTo(500000),
          );
          if (i == 10) {
            await a.dispose();
            await filling.timeout(const Duration(seconds: 3));
          }
        }
        await playing.endInput();
        expect(
          (await playing.done.timeout(const Duration(seconds: 10))).outcome,
          AudioOutcome.completed,
        );
        expect(playing.snapshot.position.inMicroseconds, greaterThan(20000000));
      } finally {
        await a.dispose();
        await b.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
