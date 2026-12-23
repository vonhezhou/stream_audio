import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_linux/src/pulse_output.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';
import 'package:stream_audio_windows/src/route.dart';

/// 在生产 worker 与真实设备之间统计提交的 PCM，只在测试进程内使用。
final class DesktopDecodeProbe implements PcmOutput {
  final events = StreamController<Map<String, Object?>>();
  final _pulse = PulseSession();
  final _windows = WindowsSession();
  late final _worker = Worker(
    _receive,
    (input) {
      _frameSize = input.bytesPerFrame;
      _output = Platform.isLinux ? _pulse.open(input) : _windows.open(input);
      return this;
    },
    watch: Platform.isLinux ? _pulse.watch : _windows.watch,
    checkRoute: Platform.isLinux ? null : _windows.checkRoute,
  );
  late final PcmOutput _output;
  late final int _frameSize;
  int _hash = 0x811c9dc5, _peak = 0, _frames = 0, _id = 0;
  final _requests = <int, Completer<void>>{};

  void _receive(Object message) {
    if (message is Reply) {
      final request = _requests.remove(message.$1)!;
      if (message.$2 == null) {
        request.complete();
      } else {
        request.completeError(message.$2!);
      }
    } else if (message is AudioPlatformEvent) {
      events.add({
        'state': message.state.name,
        'positionUs': message.position.inMicroseconds,
        'bufferedUs': message.buffered.inMicroseconds,
        'decodedFrames': _frames,
        'pcmHash': _hash,
        'pcmPeak': _peak,
        'error': message.error?.toString(),
      });
    }
  }

  Future<void> call(String method, [Object? value]) {
    final done = Completer<void>();
    _requests[++_id] = done;
    _worker.handle((_id, method, 1, value));
    return done.future;
  }

  @override
  void submit(Uint8List bytes) {
    _output.submit(bytes);
    _frames += bytes.length ~/ _frameSize;
    for (final b in bytes) {
      _hash = ((_hash ^ b) * 0x01000193) & 0xffffffff;
    }
    for (final sample in Int16List.sublistView(bytes)) {
      if (sample.abs() > _peak) _peak = sample.abs();
    }
  }

  @override
  int collect() => _output.collect();
  @override
  void pause(bool paused) => _output.pause(paused);
  @override
  void close() => _output.close();
}
