import 'dart:io';

import 'package:jni/jni.dart';

import '../lib/kotlin_bindings.dart';

void main() {
  Jni.spawn(
    classPath: [
      'native/build/classes/kotlin/main',
      ...Directory('native/build/runtime')
          .listSync()
          .whereType<File>()
          .map((f) => f.path),
    ],
  );
  final probe = StreamAudioProbe();
  final bytes = JByteArray.of([0, 1, 127, -128, -1]);
  try {
    final sum = probe.checksum(bytes);
    if (sum != 511) throw StateError('checksum=$sum, expected 511');
    if (probe.optionalLabel(null) != null)
      throw StateError('nullability mismatch');
    print('Kotlin JNI byte checksum and nullability PASS: 511');
  } finally {
    bytes.release();
    probe.release();
  }
}
