import 'dart:io';

import 'windows_all_test.dart' as windows;
import 'windows_decode_test.dart' as windows_decode;
import 'ogg_opus_test.dart' as ogg;
import 'opus_packets_test.dart' as opus;
import 'capabilities_test.dart' as capabilities;
import 'lifecycle_test.dart' as lifecycle;
import 'pcm_test.dart' as pcm;
import 'compressed_test.dart' as compressed;
import 'aac_packets_test.dart' as aac;
import 'reliability_test.dart' as reliability;
import 'transport_test.dart' as transport;
import 'mimo_fixture_test.dart' as mimo;
import 'gemini_fixture_test.dart' as gemini;

void main() {
  if (Platform.isWindows || Platform.isLinux) {
    windows.main();
    windows_decode.main();
    return;
  }
  transport.main();
  capabilities.main();
  opus.main();
  ogg.main();
  lifecycle.main();
  pcm.main();
  mimo.main();
  gemini.main();
  compressed.main();
  aac.main();
  reliability.main();
}
