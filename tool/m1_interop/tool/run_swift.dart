import 'dart:ffi';
import 'dart:typed_data';

import 'package:objective_c/objective_c.dart';

import '../lib/swift_bindings.dart';

void main() {
  DynamicLibrary.open('build/libStreamAudioProbe.dylib');
  final probe = StreamAudioProbe();
  final bytes = Uint8List.fromList([0, 1, 127, 128, 255]).toNSData();
  final sum = probe.checksum(bytes);
  if (sum != 511) throw StateError('checksum=$sum, expected 511');
  bytes.ref.release();
  probe.ref.release();
  print('Swift FFI byte checksum PASS: 511');
}
