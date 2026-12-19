import 'dart:typed_data';

/// 只合并同一批已经到达的字节流碎片。调用方在遍历结束前保持输入不变。
/// 不适用于需要保留包边界的裸 AAC / Opus。
Iterable<Uint8List> readyByteBatches(
  List<Uint8List> fragments, {
  required int maxWriteBytes,
  int maxFragments = 16,
}) sync* {
  if (maxWriteBytes < 1) {
    throw RangeError.range(maxWriteBytes, 1, null, 'maxWriteBytes');
  }
  if (maxFragments < 1) {
    throw RangeError.range(maxFragments, 1, null, 'maxFragments');
  }
  final batch = BytesBuilder(copy: false);
  var count = 0;
  for (final fragment in fragments) {
    if (fragment.isEmpty) continue;
    if (batch.length + fragment.length > maxWriteBytes && count > 0) {
      yield batch.takeBytes();
      count = 0;
    }
    var start = 0;
    while (fragment.length - start >= maxWriteBytes) {
      yield Uint8List.sublistView(fragment, start, start + maxWriteBytes);
      start += maxWriteBytes;
    }
    if (start == fragment.length) continue;
    batch.add(start == 0 ? fragment : Uint8List.sublistView(fragment, start));
    if (++count == maxFragments || batch.length == maxWriteBytes) {
      yield batch.takeBytes();
      count = 0;
    }
  }
  if (count > 0) yield batch.takeBytes();
}
