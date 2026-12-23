import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'support/sequence_probe.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const source = String.fromEnvironment('WAVE_FILES');
  const isolated = bool.fromEnvironment('NATIVE_WAVE_REFERENCE');
  const batch = isolated ? 1 : 2;
  const name = isolated
      ? 'isolated native references'
      : 'independent compressed pairs for external capture';
  testWidgets(name, (_) async {
    final files = (jsonDecode(source) as List).cast<Map<String, dynamic>>();
    expect(files, hasLength(8));
    final probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    addTearDown(() => StreamAudioPlatform.instance = probe.backend);
    for (var i = 0; i < files.length; i += batch) {
      final sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(decodedCapacity: const Duration(seconds: 1)),
      );
      try {
        await sequence.pause();
        final streams = <SequenceStream>[];
        for (final file in files.skip(i).take(batch)) {
          final stream = await sequence.openStream(switch (file['kind']) {
            'mp3' => const Mp3Input(),
            'adts' => const AdtsInput(),
            'ogg' => const OggOpusInput(),
            _ => throw StateError('Unknown input'),
          });
          final data = base64Decode(file['audio'] as String);
          await stream.write(Uint8List.sublistView(data, 0, 1));
          await stream.write(Uint8List.sublistView(data, 1));
          await stream.endInput();
          streams.add(stream);
        }
        if (isolated) {
          final clock = Stopwatch()..start();
          while (probe.output.markCount == 0) {
            if (clock.elapsed > const Duration(seconds: 5)) {
              fail('Missing marker for $i');
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          const channel = MethodChannel('dev.streamaudio/example-reliability');
          final size = await channel.invokeMethod<int>('saveWaveReference', i);
          expect(size, greaterThan(0));
          expect(probe.output.marked, [1]);
          expect(probe.output.decoderCount, 1);
          continue;
        }
        await probe.output.secondMark.future.timeout(
          const Duration(seconds: 5),
        );
        await sequence.resume();
        for (final stream in streams) {
          expect((await stream.done).outcome, AudioOutcome.completed);
        }
        expect(probe.output.opened, [1]);
        expect(probe.output.marked, [1, 1]);
        expect(probe.output.decoderCount, 2);
      } finally {
        await sequence.dispose();
      }
    }
  });
}
