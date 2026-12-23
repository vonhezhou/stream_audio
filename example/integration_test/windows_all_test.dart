import 'package:flutter_test/flutter_test.dart';

import 'capabilities_test.dart' as capabilities;
import 'decoded_sequence_test.dart' as decoded_sequence;
import 'desktop_wave_test.dart' as desktop_wave;
import 'gemini_fixture_test.dart' as gemini;
import 'lifecycle_test.dart' as lifecycle;
import 'mimo_fixture_test.dart' as mimo;
import 'pcm_sequence_test.dart' as pcm_sequence;
import 'pcm_test.dart' as pcm;
import 'transport_test.dart' as transport;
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
  group('PCM sequence', pcm_sequence.main);
  group('Decoded sequence', decoded_sequence.main);
  group('Desktop waveforms', desktop_wave.main);
}
