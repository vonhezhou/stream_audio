import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final pause in [false, true]) {
    testWidgets(
      'small PCM queue refills after ${pause ? "pause" : "underflow"}',
      (_) async {
        final player = await StreamAudioPlayer.create();
        addTearDown(player.dispose);
        final stream = await player.start(
          AudioStreamConfig(
            input: PcmInput(sampleRate: 24000, channels: 1),
            buffers: AudioBufferLimits(
              maxWriteBytes: 480,
              inputCapacityBytes: 480,
              // 暂停时可能仍有 200 ms 未播放，给后续 400 ms 预填留足空间。
              decodedCapacity: const Duration(milliseconds: 700),
              resumeWatermark: const Duration(milliseconds: 400),
            ),
          ),
        );
        final block = Uint8List(480);
        Future<void> feed(int blocks) async {
          for (var i = 0; i < blocks; i++) {
            await stream.write(block).timeout(const Duration(seconds: 3));
          }
        }

        // 每次只写 10 ms。起播后等到断供或主动暂停，再填满 400 ms 续播水位。
        await feed(20);
        if (pause) {
          if (stream.snapshot.state != AudioState.playing) {
            await stream.snapshots
                .firstWhere((s) => s.state == AudioState.playing)
                .timeout(const Duration(seconds: 3));
          }
          await stream.pause();
        } else {
          bool empty(AudioSnapshot s) =>
              s.state == AudioState.buffering &&
              s.position == const Duration(milliseconds: 200);
          if (!empty(stream.snapshot)) {
            await stream.snapshots
                .firstWhere(empty)
                .timeout(const Duration(seconds: 3));
          }
        }
        await feed(40);
        if (pause) await stream.resume();
        await feed(5);
        await stream.endInput();
        expect(
          (await stream.done.timeout(const Duration(seconds: 5))).outcome,
          AudioOutcome.completed,
        );
        expect(stream.snapshot.position, const Duration(milliseconds: 650));
      },
    );
  }
}
