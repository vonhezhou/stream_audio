// Manual hardware test: connect headphones before launching; disconnect when playing.

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'package:stream_audio_example/fixtures/pcm_tone.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('headphone disconnect terminates stream and releases writer', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      final stream = await player.start(
        AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
      );
      final block = pcmTone(frames: 2400);
      final writing = () async {
        try {
          for (var i = 0; i < 600; i++) {
            await stream.write(block);
          }
        } on AudioException catch (e) {
          expect(e.code, anyOf('routeChanged', 'cancelled'));
        }
      }();
      // ignore: avoid_print
      print(
        'ROUTE TEST: disconnect the connected headphones during playback now.',
      );
      final result = await stream.done.timeout(const Duration(seconds: 60));
      expect(result.outcome, AudioOutcome.failed);
      expect(result.error?.code, 'routeChanged');
      await writing.timeout(const Duration(seconds: 3));
      final next = await player.start(
        AudioStreamConfig(input: PcmInput(sampleRate: 24000, channels: 1)),
      );
      await next.write(block);
      await next.endInput();
      expect(
        (await next.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
    } finally {
      await player.dispose();
    }
  }, timeout: const Timeout(Duration(seconds: 90)));
}
