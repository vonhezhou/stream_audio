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
  WatchOutput? watch, {
  void Function()? checkRoute,
}) {
  runConfiguredWorker(
    client,
    (input, _) => create(input),
    watch,
    checkRoute: checkRoute,
  );
}

typedef ConfiguredOutput = PcmOutput Function(PcmInput, AudioStreamConfig);

void runConfiguredWorker(
  SendPort client,
  ConfiguredOutput create,
  WatchOutput? watch, {
  void Function()? checkRoute,
}) {
  final commands = ReceivePort();
  final worker = Worker.configured(
    client.send,
    create,
    watch: watch,
    checkRoute: checkRoute,
  );
  client.send(commands.sendPort);
  commands.cast<Request>().listen((request) {
    worker.handle(request);
    if (request.$2 == 'dispose') commands.close();
  });
}

final class Worker {
  Worker(
    void Function(Object) send,
    PcmOutput Function(PcmInput) create, {
    WatchOutput? watch,
    DecodeWindow? window,
    void Function()? checkRoute,
  }) : this.configured(
         send,
         (input, _) => create(input),
         watch: watch,
         window: window,
         checkRoute: checkRoute,
       );

  Worker.configured(
    this.send,
    this.create, {
    this.watch,
    this.window,
    this.checkRoute,
  });
  final DecodeWindow? window;
  final _decoders = <int, Worker>{};
  final WatchOutput? watch;
  // 原生监听已记录的失效可能先于 isolate 回调。仅在当前代监听有效时读取。
  final void Function()? checkRoute;
  void Function()? unwatch;
  final void Function(Object) send;
  final ConfiguredOutput create;
  final clock = Stopwatch()..start();
  Session? current;
  ({int generation, int cursor, PcmInput input, Object? route})? _recovery;
  // 首个保留段在重开期间也可能被撤销。路由约束覆盖该次冻结的所有段，
  // 滤波相位只允许第一次重开消费，不能传给后继段。
  (Uint8List, int)? _phase;
  Object? _route(PcmOutput output) =>
      output is PcmRoute ? (output as PcmRoute).routeIdentity : null;
  (int, Object)? pending;
  Timer? timer;

  AudioException? broken;
  int get now => clock.elapsedMilliseconds;

  void handle(Request request) {
    final (id, method, generation, value) = request;
    try {
      if (method == 'decoder') {
        final child = _decoders.putIfAbsent(generation, () {
          void report(Object data) => send(('decoder', generation, data));
          return Worker.configured(
            report,
            create,
            window: DecodeWindow(report),
          );
        });
        final command = value as Request;
        child.handle(command);
        if (command.$2 == 'dispose') _decoders.remove(generation);
        return;
      }
      final p = current;
      switch (method) {
        case 'open':
          if (broken != null) throw broken!;
          if (p != null) {
            throw const AudioException('busy', 'Previous stream active');
          }
          final phase = _phase;
          _phase = null;
          final (
            config,
            previous,
            cursor,
            continueItem,
          ) = value is (AudioStreamConfig, int, int, bool)
              ? value
              : (value as AudioStreamConfig, null, null, false);
          final input = config.input;
          if (_recovery?.generation != previous ||
              _recovery?.cursor != cursor) {
            _recovery = null;
          }
          final saved = _recovery;
          var opening = true;
          AudioException? invalidated;
          try {
            if (input is! PcmInput) {
              current = Compressed(
                generation,
                config,
                (pcm) => create(pcm, config),
                send,
                window: window,
              );
            }
            unwatch = watch?.call((error) {
              // 注册和创建设备时可能同步报告失效，先等资源完整交接再清理。
              if (opening) {
                invalidated ??= error;
              } else if (current?.generation == generation) {
                fail(error);
              }
            });
            if (invalidated case final error?) throw error;
            if (input is PcmInput) {
              final output = create(input, config);
              try {
                if (saved != null) {
                  // 旧连接已销毁，不能依赖旧端点的变化通知。任何源帧提交前复核。
                  if (saved.route != null && saved.route != _route(output)) {
                    throw const AudioException(
                      'routeChanged',
                      'Output changed during PCM recovery',
                    );
                  }
                  if (continueItem &&
                      saved.input.channels == input.channels &&
                      saved.input.sampleRate == input.sampleRate &&
                      output is PcmPhaseOutput &&
                      phase != null) {
                    (output as PcmPhaseOutput).restore(phase);
                  }
                }
                current = Playback(generation, input, config, output, send);
              } catch (_) {
                output.close();
                rethrow;
              }
              if (invalidated case final error?) throw error;
            }
            checkRoute?.call();
          } catch (e) {
            final reason = invalidated ?? audioError(e);
            close(reason);
            throw reason;
          } finally {
            opening = false;
          }
        case 'dispose':
          _recovery = null;
          _phase = null;
          for (final decoder in _decoders.values) {
            decoder.close();
          }
          _decoders.clear();
          close();
        case 'stop':
          if (p?.generation == generation) close();
          if (broken != null) throw broken!;
        default:
          if (p == null || p.generation != generation) {
            throw const AudioException('cancelled', 'Inactive stream');
          }
          checkRoute?.call();
          switch (method) {
            case 'acceptDecoded':
              if (p is! Compressed || window?.waiting != true) {
                throw const AudioException(
                  'invalidInput',
                  'Unexpected block acknowledgement',
                );
              }
              window!.waiting = false;
              p.lastDecode = now;
            case 'writeDecoded':
            case 'write':
              if (pending != null) {
                throw const AudioException('busy', 'Write pending');
              }
              Object bytes;
              if (method == 'writeDecoded') {
                final (source, offset, length) = value as (int, int, int);
                final buffer = _decoders[source]?.window;
                if (buffer == null || p is! Playback || p.eof) {
                  throw const AudioException(
                    'invalidInput',
                    'Missing decoder or output',
                  );
                }
                bytes = DecodedWrite(buffer.read(offset, length));
              } else {
                bytes = value is Payload ? value.materialize() : value!;
              }
              if (!p.accept(bytes)) {
                pending = (id, bytes);
                pump();
                return;
              }
            case 'markPcm':
              if (p is! Playback || pending != null) {
                throw const AudioException('invalidInput', 'Expected PCM');
              }
              p.markPcm(now);
            case 'freezePcm':
              if (p is! Playback) {
                throw const AudioException('invalidInput', 'Expected PCM');
              }
              _recovery = null;
              _phase = null;
              final cursor = p.freezePcm(now);
              final output = p.output;
              _recovery = (
                generation: generation,
                cursor: cursor,
                input: p.input,
                route: _route(output),
              );
              if (output is PcmPhaseOutput) {
                _phase = (output as PcmPhaseOutput).savePhase();
              }
              send((id, cursor));
              return;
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
      // 确认解码块只解锁下一次 pull。下一块、终态或失败就是后续通知。
      if (method != 'acceptDecoded') send((id, null));
      pump();
    } catch (e) {
      final error = audioError(e);
      if (current?.generation == generation &&
          method != 'open' &&
          error.code != 'busy') {
        fail(error);
      }
      if (method == 'acceptDecoded') {
        send(('acceptFailed', generation, error));
      } else {
        send((id, error));
      }
    }
  }

  void pump() {
    final p = current;
    if (p == null) return;
    try {
      final write = pending;
      if (write != null) checkRoute?.call();
      var accepted = false;
      final playback = switch (p) {
        Playback pcm => pcm,
        Compressed stream => stream.pcm,
        _ => null,
      };
      final measure = playback != null && playback.output is PcmLookahead;
      final previous = measure ? playback.played : 0;
      final begin = measure ? clock.elapsedMicroseconds : 0;
      // 设备归还容量后先续写原始或解码 PCM，避免把残留的半帧误判为断供。
      final refill = p is Playback && write != null;
      final done = refill
          ? p.pump(
              now,
              afterCollect: (_) {
                accepted = p.accept(write.$2);
              },
            )
          : p.pump(now);
      if (done) {
        try {
          close();
        } catch (_) {
          // close 已报告连接失效和本代失败。
          return;
        }
        p.notify(AudioState.completed);
        return;
      }
      // Ogg 的原生线程可在重试写入时唤醒，重试后再决定是否需要轮询。
      if (!refill && write != null) accepted = p.accept(write.$2);
      if (accepted) {
        pending = null;
        send((write!.$1, null));
      }
      var delay = accepted ? 1 : p.delay(now);
      if (measure && delay != null) {
        delay = playback.remainingDelay(
          delay,
          previous,
          clock.elapsedMicroseconds - begin,
        );
      }
      timer?.cancel();
      timer = delay == null ? null : Timer(Duration(milliseconds: delay), pump);
    } catch (e) {
      fail(audioError(e));
    }
  }

  void fail(AudioException error) {
    try {
      _close(error, reportFailure: true);
    } catch (_) {
      // 清理失败时 _close 已携带连接失效标记报告终态。
    }
  }

  void close([AudioException? cause]) => _close(cause, reportFailure: false);

  void _close(AudioException? cause, {required bool reportFailure}) {
    timer?.cancel();
    timer = null;
    final p = current;
    if (cause != null) _phase = null;
    current = null;
    final cancel = unwatch;
    unwatch = null;
    try {
      try {
        cancel?.call();
      } finally {
        p?.close();
      }
    } catch (e) {
      // 清理失败后本 worker 已不能重开。先通知连接，再唤醒写入方。
      broken = audioError(e);
      final reason = cause ?? broken!;
      if (p == null) {
        send(reason);
      } else {
        p.notify(AudioState.failed, reason, true);
      }
      rethrow;
    } finally {
      // 命令错误回执也会结束 Dart 流，必须先交付最后一次归还的进度。
      // 开流失败仅回复 open，清理失败已在上面带连接失效标记交付。
      if (reportFailure && broken == null) p?.notify(AudioState.failed, cause);
      if (pending != null) {
        send((
          pending!.$1,
          cause ??
              broken ??
              const AudioException('cancelled', 'Playback stopped'),
        ));
        pending = null;
      }
    }
  }
}

AudioException audioError(Object e) =>
    e is AudioException ? e : AudioException('nativeFailure', e.toString());
