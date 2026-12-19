import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'capabilities query works before, during and after player lifetime',
    (tester) async {
      final before = await StreamAudioPlayer.capabilities();
      expect(before.platform, Platform.operatingSystem);
      expect(before.osVersion, isNotEmpty);
      expect(before.inputs, contains('pcm'));
      expect(
        before.inputs.contains('mp3'),
        before.systemDecoders.contains('mp3'),
      );
      expect(
        before.inputs.contains('adts'),
        before.systemDecoders.contains('aac'),
      );
      expect(before.inputs, contains('opusPackets'));
      expect(
        Platform.isLinux ? before.systemDecoders : before.softwareDecoders,
        contains('opus'),
      );
      expect(before.inputs, contains('oggOpus'));
      final player = await StreamAudioPlayer.create();
      try {
        final stream = await player.start(
          AudioStreamConfig(
            input: PcmInput(sampleRate: 24000, channels: 1),
            startPaused: true,
          ),
        );
        expect((await StreamAudioPlayer.capabilities()).inputs, before.inputs);
        expect(stream.snapshot.state, AudioState.paused);
        await stream.stop();
      } finally {
        await player.dispose();
      }
      expect((await StreamAudioPlayer.capabilities()).inputs, before.inputs);
      // Machine-readable evidence without any audio data or device identifiers.
      // ignore: avoid_print
      print(
        'M7_CAPABILITIES ${jsonEncode({'platform': before.platform, 'osVersion': before.osVersion, 'inputs': before.inputs.toList(), 'systemDecoders': before.systemDecoders.toList()})}',
      );
    },
  );
}
