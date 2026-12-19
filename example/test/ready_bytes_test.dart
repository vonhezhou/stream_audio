import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_example/ready_bytes.dart';

void main() {
  test('flushes ready fragments at count, byte limit and end of input', () {
    final parts = [
      [1],
      <int>[],
      [2],
      [3, 4],
      [5, 6],
      [7],
    ].map(Uint8List.fromList).toList();
    expect(readyByteBatches(parts, maxWriteBytes: 3, maxFragments: 2), [
      [1, 2],
      [3, 4],
      [5, 6, 7],
    ]);
  });

  test('splits an oversized view without losing the prefix or tail', () {
    final bytes = Uint8List.fromList([99, 1, 2, 3, 4, 5, 6, 7, 88]);
    final parts = [
      Uint8List.fromList([0]),
      Uint8List.sublistView(bytes, 1, 8),
    ];
    expect(readyByteBatches(parts, maxWriteBytes: 3), [
      [0],
      [1, 2, 3],
      [4, 5, 6],
      [7],
    ]);
  });
}
