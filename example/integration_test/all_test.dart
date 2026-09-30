import 'ogg_opus_test.dart' as ogg;
import 'opus_packets_test.dart' as opus;
import 'capabilities_test.dart' as capabilities;
import 'lifecycle_test.dart' as lifecycle;
import 'pcm_test.dart' as pcm;
import 'compressed_test.dart' as compressed;
import 'aac_packets_test.dart' as aac;
import 'reliability_test.dart' as reliability;

void main() {
  capabilities.main();
  opus.main();
  ogg.main();
  lifecycle.main();
  pcm.main();
  compressed.main();
  aac.main();
  reliability.main();
}
