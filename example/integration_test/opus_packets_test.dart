import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'compressed_test.dart' show decode;

Future<List<Uint8List>> opusFixture(int channels, {String? name}) async {
  final filename = name ?? (channels == 1 ? 'mono' : 'stereo');
  final data = (await rootBundle.load('assets/audio/opus_$filename.packets'))
      .buffer
      .asUint8List();
  final packets = <Uint8List>[];
  for (var offset = 0; offset < data.length;) {
    final length = data[offset] | data[offset + 1] << 8;
    offset += 2;
    packets.add(Uint8List.fromList(data.sublist(offset, offset + length)));
    offset += length;
  }
  return packets;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final channels in [1, 2]) {
    testWidgets(
      'Opus $channels channels keeps every sample across packet batches',
      (_) async {
        final packets = await opusFixture(channels);
        Map<dynamic, dynamic>? baseline;
        for (final batch in [1, 4, 64]) {
          final result = await decode(
            'opusPackets',
            Uint8List(0),
            batch,
            opusChannels: channels,
            packets: packets,
          );
          expect(result['state'], 'completed', reason: '$result');
          expect(result['decodedFrames'], 14400);
          expect(result['positionUs'], 300000);
          expect(result['pcmPeak'], greaterThan(100));
          if (baseline != null) expect(result['pcmHash'], baseline['pcmHash']);
          baseline = result;
          // ignore: avoid_print
          print(
            'OPUS channels=$channels batch=$batch frames=${result["decodedFrames"]} hash=${result["pcmHash"]}',
          );
        }
      },
    );
  }
  testWidgets('Opus accepts 2.5ms and 120ms packet durations without padding', (
    _,
  ) async {
    for (final item in [('short', 1, 1800), ('long', 2, 86400)]) {
      final result = await decode(
        'opusPackets',
        Uint8List(0),
        3,
        opusChannels: item.$2,
        packets: await opusFixture(item.$2, name: item.$1),
      );
      expect(result['state'], 'completed', reason: '$result');
      expect(result['decodedFrames'], item.$3);
      expect(result['positionUs'], item.$3 * 1000000 ~/ 48000);
    }
  });
  testWidgets(
    'Opus empty EOF, underflow recovery, pause and restart use public API',
    (_) async {
      final player = await StreamAudioPlayer.create();
      try {
        final empty = await player.start(
          AudioStreamConfig(input: OpusPacketInput(channels: 1)),
        );
        await empty.endInput();
        expect(
          (await empty.done.timeout(const Duration(seconds: 5))).outcome,
          AudioOutcome.completed,
        );
        final packets = await opusFixture(1);
        final stream = await player.start(
          AudioStreamConfig(
            input: OpusPacketInput(channels: 1),
            startPaused: true,
          ),
        );
        await stream.writePackets(packets.take(5).toList());
        await stream.resume();
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(stream.snapshot.state, AudioState.buffering);
        await stream.writePackets(packets.skip(5).toList());
        await stream.pause();
        await stream.endInput();
        expect(stream.snapshot.state, AudioState.paused);
        await stream.resume();
        expect(
          (await stream.done.timeout(const Duration(seconds: 5))).outcome,
          AudioOutcome.completed,
        );
        expect(stream.snapshot.position.inMicroseconds, 300000);
      } finally {
        await player.dispose();
      }
    },
  );
  testWidgets(
    'Opus malformed packets fail and do not poison the next generation',
    (_) async {
      final player = await StreamAudioPlayer.create();
      try {
        final stream = await player.start(
          AudioStreamConfig(input: OpusPacketInput(channels: 1)),
        );
        // Code 3 packet without its mandatory frame-count byte.
        try {
          await stream.writePackets([
            Uint8List.fromList([3]),
          ]);
        } on AudioException catch (_) {}
        final result = await stream.done.timeout(const Duration(seconds: 5));
        expect(result.outcome, AudioOutcome.failed);
        expect(result.error?.code, 'malformedInput');
        final next = await player.start(
          AudioStreamConfig(input: OpusPacketInput(channels: 1)),
        );
        await next.writePackets(await opusFixture(1));
        await next.endInput();
        expect(
          (await next.done.timeout(const Duration(seconds: 5))).outcome,
          AudioOutcome.completed,
        );
      } finally {
        await player.dispose();
      }
    },
  );
}
