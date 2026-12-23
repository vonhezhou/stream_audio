import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';
import 'package:stream_audio_windows/src/route.dart';
import 'package:stream_audio_windows/src/wave_out.dart';

/// 无需 Flutter runner，在真实输出 isolate 中检查当前 Windows 会话。
Future<void> main() async {
  final available = WaveOut.available;
  stdout.writeln('waveOut device available: $available');
  final inbox = ReceivePort();
  final messages = StreamIterator(inbox);
  final worker = await Isolate.spawn(
    (SendPort port) {
      final session = WindowsSession();
      runWorker(
        port,
        session.open,
        session.watch,
        checkRoute: session.checkRoute,
      );
    },
    inbox.sendPort,
    onExit: inbox.sendPort,
  );
  Future<Object?> next() async {
    if (!await messages.moveNext().timeout(const Duration(seconds: 15))) {
      throw StateError('Worker disconnected');
    }
    return messages.current;
  }

  try {
    final port = await next() as SendPort;
    var id = 0;
    for (final channels in [1, 2]) {
      final input = PcmInput(sampleRate: 24000, channels: channels);
      port.send((
        ++id,
        'open',
        channels,
        AudioStreamConfig(input: input, startPaused: true),
      ));
      final reply = await next() as Reply;
      final error = reply.$2;
      if (error != null) {
        if (available || error.code != 'nativeFailure') throw error;
        stdout.writeln('$channels channel(s): $error');
        continue;
      }
      final bytes = Uint8List(2400 * input.bytesPerFrame);
      port.send((++id, 'write', channels, bytes.sublist(0, 1)));
      port.send((++id, 'write', channels, bytes.sublist(1)));
      port.send((++id, 'end', channels, null));
      port.send((++id, 'pause', channels, false));
      while (true) {
        final message = await next();
        if (message is Reply && message.$2 != null) throw message.$2!;
        if (message is! AudioPlatformEvent) continue;
        if (message.error != null) throw message.error!;
        if (message.state == AudioState.completed) {
          if (message.position != const Duration(milliseconds: 100)) {
            throw StateError('Wrong position: ${message.position}');
          }
          stdout.writeln('$channels channel(s): ${message.position}');
          break;
        }
      }
    }
    port.send((++id, 'dispose', 0, null));
    if (await next() != (id, null) || await next() != null) {
      throw StateError('Worker did not dispose cleanly');
    }
  } finally {
    worker.kill();
    await messages.cancel();
    inbox.close();
  }
}
