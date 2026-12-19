import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:stream_audio_platform_interface/audio_models.dart';

import 'compressed.dart';
import 'playback.dart';
import 'output.dart';

typedef WatchOutput = void Function() Function(void Function(AudioException));

typedef Request = (int, String, int, Object?);
typedef Reply = (int, AudioException?);

// 同步复制调用者的有效字节区间，跨 isolate 转交所有权，不携带原始大缓冲。
final class Payload {
  Payload(Uint8List bytes)
    : data = TransferableTypedData.fromList([bytes]),
      lengths = null;
  Payload.packets(List<Uint8List> packets)
    : data = TransferableTypedData.fromList(packets),
      lengths = packets.map((p) => p.length).toList(growable: false);
  final TransferableTypedData data;
  final List<int>? lengths;

  Object materialize() {
    final buffer = data.materialize();
    if (lengths == null) return buffer.asUint8List();
    var offset = 0;
    return lengths!
        .map((size) {
          final packet = buffer.asUint8List(offset, size);
          offset += size;
          return packet;
        })
        .toList(growable: false);
  }
}

void runWorker(
  SendPort client,
  PcmOutput Function(PcmInput) create,
  WatchOutput? watch,
) {
  final commands = ReceivePort();
  final worker = Worker(client.send, create, watch: watch);
  client.send(commands.sendPort);
  commands.cast<Request>().listen((request) {
    worker.handle(request);
    if (request.$2 == 'dispose') commands.close();
  });
}

final class Worker {
  Worker(this.send, this.create, {this.watch});
  final WatchOutput? watch;
  void Function()? unwatch;
  final void Function(Object) send;
  final PcmOutput Function(PcmInput) create;
  final clock = Stopwatch()..start();
  Session? current;
  (int, Object)? pending;
  Timer? timer;

  AudioException? broken;
  int get now => clock.elapsedMilliseconds;

  void handle(Request request) {
    final (id, method, generation, value) = request;
    try {
      final p = current;
      switch (method) {
        case 'open':
          if (broken != null) throw broken!;
          if (p != null) {
            throw const AudioException('busy', 'Previous stream active');
          }
          final config = value as AudioStreamConfig;
          final input = config.input;
          try {
            if (input is! PcmInput) {
              current = Compressed(generation, config, create, send);
            }
            unwatch = watch?.call((error) {
              if (current?.generation == generation) fail(error);
            });
            if (input is! PcmInput) break;
            final output = create(input);
            try {
              current = Playback(generation, input, config, output, send);
            } catch (_) {
              output.close();
              rethrow;
            }
          } catch (_) {
            close();
            rethrow;
          }
        case 'dispose':
          close();
        case 'stop':
          if (p?.generation == generation) close();
          if (broken != null) throw broken!;
        default:
          if (p == null || p.generation != generation) {
            throw const AudioException('cancelled', 'Inactive stream');
          }
          switch (method) {
            case 'write':
              if (pending != null) {
                throw const AudioException('busy', 'Write pending');
              }
              final bytes = value is Payload ? value.materialize() : value!;
              if (!p.accept(bytes)) {
                pending = (id, bytes);
                pump();
                return;
              }
            case 'end':
              if (pending != null) {
                throw const AudioException('busy', 'Write pending');
              }
              p.end(now);
            case 'pause':
              p.pause(value as bool, now);
            default:
              throw const AudioException('invalidInput', 'Invalid operation');
          }
      }
      send((id, null));
      pump();
    } catch (e) {
      final error = audioError(e);
      send((id, error));
      if (current?.generation == generation &&
          method != 'open' &&
          error.code != 'busy') {
        fail(error);
      }
    }
  }

  void pump() {
    final p = current;
    if (p == null) return;
    try {
      if (p.pump(now)) {
        try {
          close();
        } catch (e) {
          p.notify(AudioState.failed, audioError(e));
          return;
        }
        p.notify(AudioState.completed);
        return;
      }
      final write = pending;
      // Ogg 的原生线程可在重试写入时唤醒，重试后再决定是否需要轮询。
      final accepted = write != null && p.accept(write.$2);
      if (accepted) {
        pending = null;
        send((write.$1, null));
      }
      final delay = accepted ? 1 : p.delay(now);
      timer?.cancel();
      timer = delay == null ? null : Timer(Duration(milliseconds: delay), pump);
    } catch (e) {
      fail(audioError(e));
    }
  }

  void fail(AudioException error) {
    final p = current;
    try {
      close(error);
    } catch (e) {
      error = audioError(e);
    }
    p?.notify(AudioState.failed, error);
  }

  void close([AudioException? cause]) {
    timer?.cancel();
    timer = null;
    final p = current;
    current = null;
    unwatch?.call();
    unwatch = null;
    if (pending != null) {
      send((
        pending!.$1,
        cause ?? const AudioException('cancelled', 'Playback stopped'),
      ));
      pending = null;
    }
    try {
      p?.close();
    } catch (e) {
      broken = audioError(e);
      rethrow;
    }
  }
}

AudioException audioError(Object e) =>
    e is AudioException ? e : AudioException('nativeFailure', e.toString());
