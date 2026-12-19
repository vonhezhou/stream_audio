import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'compressed_test.dart' show decode;

// 单独运行，避免将系统解码器的可选能力列为全平台保证。
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('MPEG-2.5 Layer III 8 kHz preserves frames across chunks', (
    _,
  ) async {
    final data = (await rootBundle.load('assets/audio/tone_mpeg25.mp3')).buffer
        .asUint8List();
    // 24 kbps CBR、无 ID3/Xing，每帧 216 字节，对应 576 个样本。
    Map<dynamic, dynamic>? baseline;
    for (final chunk in [0, 17]) {
      final result = await decode('mp3', data, chunk);
      expect(result['state'], 'completed', reason: '$result');
      expect(result['pcmPeak'], greaterThan(100));
      expect(result['decodedFrames'], 12 * 576);
      expect(result['positionUs'], 864000);
      if (baseline != null) expect(result['pcmHash'], baseline['pcmHash']);
      baseline = result;
    }
  });
}
