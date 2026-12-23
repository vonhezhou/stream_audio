// 用实际冻结位置离线复核相位，隔离服务端调度与回执时序。
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'client_queue.dart' as probe;

Future<void> main(List<String> args) async {
  probe.lib = DynamicLibrary.open('${args[0]}/client.dylib');
  final data = File(args[1]).readAsBytesSync();
  final source = int.parse(args[2]);
  final target = int.parse(args[3]);
  final expected = await probe.referenceAudio('${args[0]}/client', data);
  for (final block in [1, 37, 480, 960]) {
    final history = probe.PhaseHistory(24000);
    final end = (source + 24000).clamp(0, data.length ~/ 4);
    for (int i = 0; i < end; i += block) {
      history.append(
        Uint8List.sublistView(data, i * 4, (i + block).clamp(0, end) * 4),
      );
    }
    final state = history.snapshot(source, target);
    final converter = probe.Converter(aligned: true);
    try {
      converter.restore(state);
      for (int i = source * 4; i < data.length; i += block * 4) {
        converter.submit(
          Uint8List.sublistView(data, i, (i + block * 4).clamp(0, data.length)),
        );
        converter.collect();
      }
      converter.finish();
      converter.collect();
      final actual = converter.audio.toBytes();
      if (actual.length + target * 4 != expected.length ||
          converter.returned + source != data.length ~/ 4) {
        throw StateError('Wrong duration or source cursor');
      }
      for (int i = 0; i < actual.length; i++) {
        if (actual[i] != expected[i + target * 4]) {
          throw StateError('Mismatch at byte $i');
        }
      }
      stdout.writeln(
        'block=$block warmup=${state.$1.length ~/ 4} discard=${state.$2} matched=${actual.length ~/ 4}',
      );
    } finally {
      converter.close();
    }
  }
}
