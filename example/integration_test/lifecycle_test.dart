import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  playerLifecycleTests();

  testWidgets(
    'native dispose invalidates the ID and protocol mismatch is rejected',
    (tester) async {
      const channel = MethodChannel('dev.streamaudio/control');
      await expectLater(
        channel.invokeMethod<void>('create', {'protocol': 999}),
        throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', 'protocol'),
        ),
      );
      final id = await channel.invokeMethod<int>('create', {'protocol': 1});
      expect(id, isPositive);
      await channel.invokeMethod<void>('dispose', {'playerId': id});
      await expectLater(
        channel.invokeMethod<void>('open', {'playerId': id, 'generation': 1}),
        throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', 'disposed'),
        ),
      );
    },
  );
}

void playerLifecycleTests() {
  testWidgets(
    'native handles are independent, reusable, and explicitly reject unsupported AAC profile',
    (tester) async {
      final first = await StreamAudioPlayer.create();
      final second = await StreamAudioPlayer.create();
      try {
        await expectLater(
          first.start(
            AudioStreamConfig(
              input: AacPacketInput(
                audioSpecificConfig: Uint8List.fromList([0x2b, 0x08]),
              ),
            ),
          ),
          throwsA(
            isA<AudioException>().having(
              (e) => e.code,
              'code',
              'unsupportedFormat',
            ),
          ),
        );
        await first.dispose();
        // Disposing another player cannot unregister this player's native handle.
        await expectLater(
          second.start(
            AudioStreamConfig(
              input: AacPacketInput(
                audioSpecificConfig: Uint8List.fromList([0x2b, 0x08]),
              ),
            ),
          ),
          throwsA(
            isA<AudioException>().having(
              (e) => e.code,
              'code',
              'unsupportedFormat',
            ),
          ),
        );
      } finally {
        await first.dispose();
        await second.dispose();
      }
      for (var i = 0; i < 30; i++) {
        final player = await StreamAudioPlayer.create();
        await player.dispose();
        await player.dispose();
      }
    },
  );
}
