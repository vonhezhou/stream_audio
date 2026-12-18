import 'capabilities_test.dart' as capabilities;
import 'gemini_fixture_test.dart' as gemini;
import 'lifecycle_test.dart' as lifecycle;
import 'transport_test.dart' as transport;
import 'mimo_fixture_test.dart' as mimo;
import 'pcm_test.dart' as pcm;
import 'windows_compressed_test.dart' as compressed;
import 'windows_opus_test.dart' as opus;

void main() {
  capabilities.main();
  lifecycle.playerLifecycleTests();
  transport.inputReuseTests();
  pcm.main();
  compressed.main();
  opus.main();
  mimo.main();
  gemini.main();
}
