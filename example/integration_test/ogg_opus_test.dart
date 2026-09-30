import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'compressed_test.dart' show decode;

Future<Uint8List> fixture(String name) async =>
    (await rootBundle.load('assets/audio/opus_$name.ogg')).buffer.asUint8List();

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final name in ['mono', 'stereo', 'mono_mapping1', 'stereo_mapping1']) {
    testWidgets('Ogg Opus $name applies pre-skip and end trim across chunks', (
      _,
    ) async {
      final data = await fixture(name);
      Map<dynamic, dynamic>? baseline = name.contains('mapping1')
          ? await decode('oggOpus', await fixture(name.split('_').first), 511)
          : null;
      for (final chunk in [0, 1, -1]) {
        final result = await decode('oggOpus', data, chunk);
        expect(result['state'], 'completed', reason: '$result');
        expect(result['decodedFrames'], 14400);
        expect(result['positionUs'], 300000);
        expect(result['pcmPeak'], greaterThan(100));
        if (baseline != null) expect(result['pcmHash'], baseline['pcmHash']);
        baseline = result;
        // ignore: avoid_print
        print(
          'OGG $name chunk=$chunk frames=${result['decodedFrames']} hash=${result['pcmHash']}',
        );
      }
    });
  }
  testWidgets(
    'Ogg library tail recovery and unsupported stream errors remain reusable',
    (_) async {
      final data = await fixture('mono');
      final corrupt = Uint8List.fromList(data)..[data.length - 1] ^= 1;
      for (final bytes in [data.sublist(0, data.length - 1), corrupt]) {
        final result = await decode('oggOpus', bytes, 17);
        expect(result['state'], 'completed');
        expect(
          result['decodedFrames'],
          14088,
        ); // libogg drops the damaged tail page
      }
      final player = await StreamAudioPlayer.create();
      try {
        for (final bytes in [
          Uint8List.fromList([...data, ...data]),
          Uint8List(128),
        ]) {
          final stream = await player.start(
            AudioStreamConfig(input: const OggOpusInput()),
          );
          try {
            await stream.write(bytes);
            await stream.endInput();
          } on AudioException catch (_) {}
          final result = await stream.done.timeout(const Duration(seconds: 5));
          expect(result.outcome, AudioOutcome.failed);
          expect(result.error?.code, 'malformedInput');
        }
        final next = await player.start(
          AudioStreamConfig(input: const OggOpusInput()),
        );
        await next.write(data);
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
  testWidgets('Ogg starvation, paused EOF and empty input preserve lifecycle', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      final empty = await player.start(
        AudioStreamConfig(input: const OggOpusInput()),
      );
      await empty.endInput();
      expect(
        (await empty.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
      final stream = await player.start(
        AudioStreamConfig(input: const OggOpusInput()),
      );
      final data = await fixture('mono');
      await stream.write(data.sublist(0, data.length ~/ 2));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(stream.snapshot.state, AudioState.buffering);
      await stream.pause();
      await stream.write(data.sublist(data.length ~/ 2));
      await stream.endInput();
      await Future<void>.delayed(const Duration(milliseconds: 100));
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
  });
  testWidgets(
    'Ogg stop cancels header read and paused decoder output repeatedly',
    (_) async {
      final player = await StreamAudioPlayer.create();
      try {
        final data = await fixture('stereo');
        for (var i = 0; i < 12; i++) {
          final stream = await player.start(
            AudioStreamConfig(input: const OggOpusInput(), startPaused: true),
          );
          await stream.write(i.isEven ? data.sublist(0, 9) : data);
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await stream.stop().timeout(const Duration(seconds: 5));
        }
      } finally {
        await player.dispose();
      }
    },
  );
}
