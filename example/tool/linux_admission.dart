// 将小块接收成本与播放时钟、解码速度和队列背压分开测量。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

void _echo(SendPort destination) {
  final requests = ReceivePort();
  destination.send(requests.sendPort);
  requests.listen((value) {
    if (value == null) {
      requests.close();
    } else {
      destination.send(
        value is Payload ? (value.materialize() as Uint8List).length : value,
      );
    }
  });
}

int _ticks() {
  final stat = File('/proc/self/stat').readAsStringSync();
  final fields = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
  return int.parse(fields[11]) + int.parse(fields[12]);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    if (!Platform.isLinux || !kProfileMode) {
      throw StateError('Linux Profile only');
    }
    final log = File('admission.jsonl')..createSync(exclusive: true);
    final hz = int.parse(
      (Process.runSync('getconf', ['CLK_TCK']).stdout as String).trim(),
    );
    final fixture = (await rootBundle.load('assets/audio/tone.aac')).buffer
        .asUint8List();
    final replies = ReceivePort();
    final events = StreamIterator<dynamic>(replies);
    await Isolate.spawn(_echo, replies.sendPort);
    if (!await events.moveNext()) throw StateError('No echo worker');
    final port = events.current as SendPort;
    // 相同媒体字节数，暂停流可一次容纳全部输入，不需要等待音频设备归还。
    final config = AudioStreamConfig(
      input: const AdtsInput(),
      startPaused: true,
      buffers: AudioBufferLimits(inputCapacityBytes: 262144),
    );
    final chunks = [
      for (var i = 0; i < fixture.length; i += 17)
        Uint8List.sublistView(fixture, i, min(i + 17, fixture.length)),
    ];
    const modes = ['frame', 'echo', 'transfer', 'connection', 'public'];
    for (var round = -1; round < 4; round++) {
      for (final kind in round.isEven ? modes : modes.reversed) {
        final framer = Framer(config);
        final connection = kind == 'connection'
            ? await StreamAudioPlatform.instance.create()
            : null;
        await connection?.open(1, config);
        final player = kind == 'public'
            ? await StreamAudioPlayer.create()
            : null;
        final stream = await player?.start(config);
        final batches = round < 0 ? 2 : 32;
        var frames = 0;
        try {
          final before = _ticks();
          final watch = Stopwatch()..start();
          for (var i = 0; i < batches; i++) {
            for (final bytes in chunks) {
              switch (kind) {
                case 'frame':
                  if (!framer.accept(bytes)) throw StateError('Framer blocked');
                  while (framer.next(eof: false) != null) {
                    frames++;
                  }
                case 'echo':
                case 'transfer':
                  port.send(kind == 'echo' ? bytes.length : Payload(bytes));
                  if (!await events.moveNext() ||
                      events.current != bytes.length) {
                    throw StateError('Missing acknowledgement');
                  }
                case 'connection':
                  await connection!.write(1, bytes);
                case 'public':
                  await stream!.write(bytes);
              }
            }
          }
          watch.stop();
          final used = _ticks() - before;
          if (kind == 'frame' &&
              (frames != batches * 9 || framer.length != 0)) {
            throw StateError('Invalid framing');
          }
          if (round >= 0) {
            final row = {
              'round': round,
              'kind': kind,
              'calls': batches * chunks.length,
              'cpuMs': used * 1000 / hz,
              'wallUs': watch.elapsedMicroseconds,
            };
            log.writeAsStringSync(
              '${jsonEncode(row)}\n',
              mode: FileMode.append,
            );
          }
        } finally {
          await player?.dispose();
          await connection?.dispose();
        }
      }
    }
    port.send(null);
    await events.cancel();
    replies.close();
    exit(0);
  } catch (e, stack) {
    stderr.writeln('$e\n$stack');
    exit(1);
  }
}
