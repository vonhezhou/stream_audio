// 可选的旧版 Android 与 Apple 构建回归。包含 MPEG-2.5，不并入通用能力矩阵。
import 'dart:io';

import 'android_refill_test.dart' as refill;
import 'mpeg25_test.dart' as mp3;
import 'opus_packets_test.dart' as opus;
import 'pcm_test.dart' as pcm;
import 'route_contract_test.dart' as route;

void main() {
  pcm.main();
  if (Platform.isAndroid) refill.main();
  mp3.main();
  opus.main();
  route.main();
}
