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
