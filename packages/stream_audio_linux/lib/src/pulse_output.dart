import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

final _lib = DynamicLibrary.open('libstream_audio_linux.so');
typedef _Handle = Pointer<Void>;
final _connect = _lib.lookupFunction<_Handle Function(), _Handle Function()>(
  'sa_connect',
);
final _disconnect = _lib
    .lookupFunction<Void Function(_Handle), void Function(_Handle)>(
      'sa_disconnect',
    );
final _check = _lib
    .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>('sa_check');
final _play = _lib
    .lookupFunction<
      Int32 Function(_Handle, Int32, Int32),
      int Function(_Handle, int, int)
    >('sa_play');
final _write = _lib
    .lookupFunction<
      Int32 Function(_Handle, Pointer<Uint8>, Int32),
      int Function(_Handle, Pointer<Uint8>, int)
    >('sa_write');
final _collect = _lib
    .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(
      'sa_collect',
    );
final _pause = _lib
    .lookupFunction<Int32 Function(_Handle, Int32), int Function(_Handle, int)>(
      'sa_pause',
    );

int _result(int status) {
  if (status == -2) {
    throw const AudioException('routeChanged', 'PulseAudio output changed');
  }
  if (status < 0) {
    throw const AudioException(
      'mediaServicesReset',
      'PulseAudio connection failed',
    );
  }
  return status;
}

// 每个 player 的 worker 独占一个实例，压缩流在获知格式后才创建输出。
final class PulseSession {
  _Handle _handle = nullptr;
  void Function() watch(void Function(AudioException) onError) {
    _handle = _connect();
    if (_handle == nullptr) {
      throw const AudioException(
        'nativeFailure',
        'Cannot connect to PulseAudio',
      );
    }
    final timer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      try {
        _result(_check(_handle));
      } on AudioException catch (e) {
        onError(e);
      }
    });
    return () {
      timer.cancel();
      _disconnect(_handle);
      _handle = nullptr;
    };
  }

  PulseOutput open(PcmInput input) => PulseOutput._(_handle, input);

  static bool available() {
    try {
      final handle = _connect();
      if (handle == nullptr) return false;
      _disconnect(handle);
      return true;
    } on ArgumentError {
      return false;
    }
  }
}

final class PulseOutput implements PcmOutput {
  PulseOutput._(this._handle, PcmInput input) {
    _result(_play(_handle, input.sampleRate, input.channels));
    // Playback 每块最多 20 ms。
    _capacity = (input.sampleRate ~/ 50) * input.bytesPerFrame;
    _data = calloc<Uint8>(_capacity);
  }
  final _Handle _handle;
  late final int _capacity;
  late final Pointer<Uint8> _data;
  @override
  void submit(Uint8List bytes) {
    _data.asTypedList(_capacity).setAll(0, bytes);
    _result(_write(_handle, _data, bytes.length));
  }

  @override
  int collect() => _result(_collect(_handle));
  @override
  void pause(bool paused) {
    _result(_pause(_handle, paused ? 1 : 0));
  }

  @override
  void close() => calloc.free(_data);
}
