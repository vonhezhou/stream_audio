import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'support/sequence_probe.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // 单独启动宿主且不绘制 Flutter 首帧，确保启动期的同步屏障仍可能存在。
  test(
    'Ogg sequence sustains playback before the first Flutter frame',
    () async {
      final data = await rootBundle.load('assets/audio/opus_speech_8s.ogg');
      final probe = SequenceProbe(StreamAudioPlatform.instance);
      StreamAudioPlatform.instance = probe;
      addTearDown(() => StreamAudioPlatform.instance = probe.backend);
      final sequence = await AudioSequence.create();
      addTearDown(sequence.dispose);
      final stream = await sequence.openStream(const OggOpusInput());
      // 文件全部交付，但延迟封口，避免 draining 掩盖中途耗尽。
      final playback = stream.snapshots.firstWhere(
        (s) =>
            s.position > Duration.zero &&
            (s.state == AudioState.buffering ||
                s.position >= const Duration(seconds: 7)),
      );
      await stream.write(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      );
      final snapshot = await playback.timeout(const Duration(seconds: 15));
      expect(
        snapshot.state,
        AudioState.playing,
        reason: 'position=${snapshot.position}',
      );
      await stream.endInput();
      expect(
        (await stream.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
      expect(stream.snapshot!.position, const Duration(seconds: 8));
      expect(probe.output.decoderCount, 1);
      expect(probe.output.markCount, 1);
    },
  );
}
