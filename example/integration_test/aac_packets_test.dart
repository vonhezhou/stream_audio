import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'compressed_test.dart' show decode, control;

List<Uint8List> splitAdts(Uint8List data) {
  final packets = <Uint8List>[];
  for (var i = 0; i < data.length;) {
    final length =
        ((data[i + 3] & 3) << 11) | (data[i + 4] << 3) | (data[i + 5] >> 5);
    final header = data[i + 1] & 1 == 1 ? 7 : 9;
    packets.add(Uint8List.fromList(data.sublist(i + header, i + length)));
    i += length;
  }
  return packets;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  aacPlaybackTests();
  testWidgets(
    'native raw AAC rejects unsupported ASC and malformed packet envelopes',
    (_) async {
      final id = await control.invokeMethod<int>('create', {'protocol': 1});
      Future<void> call(String method, Map<String, Object?> extra) =>
          control.invokeMethod<void>(method, {
            'playerId': id,
            'generation': 1,
            ...extra,
          });
      Matcher error(String code) =>
          throwsA(isA<PlatformException>().having((e) => e.code, 'code', code));
      try {
        for (final asc in [
          <int>[0x13],
          [0x2b, 0x08],
          [0x13, 0x0c],
          [0x17, 0x88],
          [0x13, 0x08, 0],
        ]) {
          final config = AudioStreamConfig(input: const AdtsInput())
              .toMessage();
          config['input'] = {
            'kind': 'aacPackets',
            'asc': Uint8List.fromList(asc),
          };
          await expectLater(
            call('open', {'config': config}),
            error(asc.length == 1 ? 'invalidInput' : 'unsupportedFormat'),
          );
        }
        await call('open', {
          'config': AudioStreamConfig(
            input: AacPacketInput(
              audioSpecificConfig: Uint8List.fromList([0x13, 0x08]),
            ),
          ).toMessage(),
        });
        await expectLater(
          call('write', {'bytes': Uint8List(1)}),
          error('invalidInput'),
        );
        for (final packets in [
          [Uint8List(0)],
          [
            Uint8List.fromList([255, 241, 0]),
          ],
          ['bad'],
        ]) {
          await expectLater(
            call('writePackets', {'packets': packets}),
            error('invalidInput'),
          );
        }
        for (final packets in [
          List.generate(65, (_) => Uint8List(1)),
          [Uint8List(8193)],
          List.generate(9, (_) => Uint8List(8192)),
        ]) {
          await expectLater(
            call('writePackets', {'packets': packets}),
            error('inputTooLarge'),
          );
        }
        await call('writePackets', {'packets': <Uint8List>[]});
        await call('endInput', {});
      } finally {
        await control.invokeMethod<void>('dispose', {'playerId': id});
      }
    },
  );
}

void aacPlaybackTests() {
  for (final stereo in [false, true]) {
    testWidgets(
      'raw AAC ${stereo ? "stereo" : "mono"} matches ADTS across packet batches',
      (_) async {
        final data = (await rootBundle.load(
          'assets/audio/tone${stereo ? "_stereo" : ""}.aac',
        )).buffer.asUint8List();
        final baseline = await decode('adts', data, 0);
        final packets = splitAdts(data);
        final asc = Uint8List.fromList(stereo ? [0x11, 0x90] : [0x13, 0x08]);
        for (final batch in [1, 3, 64, 3, 3, 3, 3]) {
          final result = await decode(
            'aacPackets',
            Uint8List(0),
            batch,
            asc: asc,
            packets: packets,
          );
          expect(result['state'], 'completed', reason: '$result');
          for (final key in ['decodedFrames', 'pcmHash', 'positionUs']) {
            expect(result[key], baseline[key], reason: '$key batch=$batch');
          }
          // ignore: avoid_print
          print(
            'AAC stereo=$stereo batch=$batch frames=${result["decodedFrames"]} hash=${result["pcmHash"]}',
          );
        }
      },
    );
  }
  testWidgets('raw AAC releases codec input budget across full batches', (
    _,
  ) async {
    final data = (await rootBundle.load('assets/audio/tone_stereo.aac')).buffer
        .asUint8List();
    final batch = splitAdts(data);
    // 单批能放入 8 KiB，但两批放不下，后续写入必须等解码器归还输入槽。
    final packets = [for (var i = 0; i < 5; i++) ...batch];
    Future<Map<dynamic, dynamic>> run(int capacity) => decode(
      'aacPackets',
      Uint8List(0),
      batch.length,
      packets: packets,
      asc: Uint8List.fromList([0x11, 0x90]),
      buffers: AudioBufferLimits(
        maxWriteBytes: 8192,
        inputCapacityBytes: capacity,
      ),
    );
    final reference = await run(65536);
    final bounded = await run(8192);
    expect(reference['state'], 'completed');
    expect(bounded['state'], 'completed', reason: '$bounded');
    for (final key in ['decodedFrames', 'pcmHash', 'positionUs']) {
      expect(bounded[key], reference[key], reason: key);
    }
  });

  testWidgets('raw AAC paused EOF, backpressure cancellation and restart', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    final input = AacPacketInput(
      audioSpecificConfig: Uint8List.fromList([0x13, 0x08]),
    );
    try {
      var stream = await player.start(
        AudioStreamConfig(input: input, startPaused: true),
      );
      await stream.endInput();
      expect(
        (await stream.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
      stream = await player.start(
        AudioStreamConfig(
          input: input,
          startPaused: true,
          buffers: AudioBufferLimits(
            maxWriteBytes: 8192,
            inputCapacityBytes: 8192,
          ),
        ),
      );
      final data = (await rootBundle.load('assets/audio/tone.aac')).buffer
          .asUint8List();
      final packets = splitAdts(data);
      var cancelled = false, finished = false;
      final writing = () async {
        try {
          for (var i = 0; i < 100; i++) {
            await stream.writePackets(packets);
          }
        } on AudioException catch (e) {
          expect(e.code, 'cancelled');
          cancelled = true;
        }
        finished = true;
      }();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(finished, false);
      expect(stream.snapshot.position, Duration.zero);
      expect(
        stream.snapshot.buffered.inMicroseconds,
        lessThanOrEqualTo(500000),
      );
      await stream.stop();
      await writing.timeout(const Duration(seconds: 3));
      expect(cancelled, true);
      stream = await player.start(
        AudioStreamConfig(input: input, startPaused: true),
      );
      await stream.writePackets(packets);
      await stream.endInput();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(stream.snapshot.position, Duration.zero);
      await stream.resume();
      expect(
        (await stream.done.timeout(const Duration(seconds: 10))).outcome,
        AudioOutcome.completed,
      );
    } finally {
      await player.dispose();
    }
  });
}
