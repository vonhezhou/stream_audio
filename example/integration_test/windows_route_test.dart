// 接入专项。启动前准备两个可用的桌面播放端点，收到提示后切换默认输出。
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('default render switch releases a paused writer and reopens', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    final pcm = PcmInput(sampleRate: 24000, channels: 1);
    try {
      final stream = await player.start(
        AudioStreamConfig(
          input: pcm,
          startPaused: true,
          buffers: AudioBufferLimits(
            inputCapacityBytes: 4800,
            maxWriteBytes: 4800,
            decodedCapacity: const Duration(milliseconds: 100),
            resumeWatermark: const Duration(milliseconds: 80),
          ),
        ),
      );
      final data = Uint8List(4800);
      await stream.write(data);
      await stream.write(data);
      var settled = false;
      final blocked = stream
          .write(data)
          .then<String?>(
            (_) => null,
            onError: (Object e) => (e as AudioException).code,
          )
          .whenComplete(() {
            settled = true;
          });
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(settled, isFalse);
      // ignore: avoid_print
      print(Platform.isLinux ? 'LINUX_SWITCH_READY' : 'WINDOWS_SWITCH_READY');
      final result = await stream.done.timeout(const Duration(seconds: 30));
      expect(result.error?.code, 'routeChanged');
      expect(await blocked.timeout(const Duration(seconds: 3)), 'routeChanged');
      expect(stream.snapshot.buffered, Duration.zero);
      final next = await player.start(AudioStreamConfig(input: pcm));
      await next.write(data);
      await next.endInput();
      expect(
        (await next.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
      expect(next.snapshot.position.inMilliseconds, 100);
    } finally {
      await player.dispose();
    }
  });
}
