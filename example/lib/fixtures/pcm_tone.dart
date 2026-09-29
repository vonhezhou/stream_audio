import 'dart:math';
import 'dart:typed_data';

/// Deterministic, original 440 Hz s16le fixture with a quiet envelope.
Uint8List pcmTone({
  int sampleRate = 24000,
  int channels = 1,
  int frames = 6000,
}) {
  final data = ByteData(frames * channels * 2);
  for (var f = 0; f < frames; f++) {
    final envelope = min(1.0, min(f / 120, (frames - 1 - f) / 120));
    final sample = (sin(2 * pi * 440 * f / sampleRate) * 2000 * envelope)
        .round();
    for (var c = 0; c < channels; c++) {
      data.setInt16((f * channels + c) * 2, sample, Endian.little);
    }
  }
  return data.buffer.asUint8List();
}
