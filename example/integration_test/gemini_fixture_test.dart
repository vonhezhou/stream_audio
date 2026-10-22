import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'support/captured_pcm_fixture.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final kind in ['continuous', 'jitter', 'long_continuous']) {
    testWidgets('captured Gemini PCM $kind drains and recovers', (_) async {
      final isLong = kind == 'long_continuous';
      final isJitter = kind == 'jitter';
      await verifyCapturedPcm(
        provider: 'gemini',
        kind: kind,
        expectedBytes: isLong ? 2323200 : 120960,
        expectedChunks: isLong ? 1210 : 63,
        // 原始序列也有供给间隙，正常回放允许断粮，但每次必须恢复。
        expectUnderrun: isJitter ? true : null,
        verifyBackpressure: isLong,
        // 首块只有 40 ms；抖动用例需先启播，才能观察随后的 850 ms 断供。
        buffers: isJitter
            ? AudioBufferLimits(
                startupWatermark: const Duration(milliseconds: 20),
              )
            : null,
      );
    });
  }
}
