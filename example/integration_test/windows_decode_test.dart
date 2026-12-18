import 'package:integration_test/integration_test.dart';

import 'aac_packets_test.dart' as aac;
import 'compressed_test.dart' as compressed;
import 'ogg_opus_test.dart' as ogg;
import 'opus_packets_test.dart' as opus;
import 'reliability_test.dart' as reliability;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  compressed.main();
  aac.aacPlaybackTests();
  opus.main();
  ogg.main();
  reliability.main();
}
