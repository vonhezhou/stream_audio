import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

import 'resampler.dart';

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
final _routeId = _lib
    .lookupFunction<Uint64 Function(_Handle), int Function(_Handle)>(
      'sa_route_id',
    );
final _routeFormat = _lib
    .lookupFunction<Uint64 Function(_Handle), int Function(_Handle)>(
      'sa_route_format',
    );
final _target = _lib
    .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(
      'sa_resample_target',
    );
final _resampler = ResamplerBindings(_lib);
final _play = _lib
    .lookupFunction<
      Int32 Function(_Handle, Int32, Int32),
      int Function(_Handle, int, int)
    >('sa_play');
final _playShort = _lib
    .lookupFunction<
      Int32 Function(_Handle, Int32, Int32),
      int Function(_Handle, int, int)
    >('sa_play_short');
final _write = _lib
    .lookupFunction<
      Int32 Function(_Handle, Pointer<Uint8>, Int32),
      int Function(_Handle, Pointer<Uint8>, int)
    >('sa_write');
final _collect = _lib
    .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(
      'sa_collect',
    );
final _frozenPrefix = _lib
    .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(
      'sa_frozen_prefix',
    );
final _pause = _lib
    .lookupFunction<Int32 Function(_Handle, Int32), int Function(_Handle, int)>(
      'sa_pause',
    );

int _result(int status) {
  if (status == -3) {
    throw const AudioException('outputStalled', 'PulseAudio control timed out');
  }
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

  PcmOutput openConfigured(PcmInput input, AudioStreamConfig config) {
    // 目标格式高 32 位是端点采样率。直通和客户端转换都可使用短目标，
    // 仍需服务端重采样时保留原目标，不改动其缓冲策略。
    final short =
        config.buffers.decodedCapacity <= const Duration(milliseconds: 20);
    PulseOutput openDevice(PcmInput format) =>
        short && format.sampleRate == (_routeFormat(_handle) >> 32)
        ? PulseOutput._(_handle, format, short: true)
        : open(format);

    if (_target(_handle) == 0) return openDevice(input);
    return openResampled(
      input,
      config.buffers,
      openDevice,
      (sink, capacity, conversion) => ResampledOutput(
        _resampler,
        sink,
        channels: input.channels,
        conversion: conversion,
        historyCapacity: config.input is PcmInput ? capacity : null,
      ),
    );
  }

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

final class PulseOutput implements PcmPartialCredit, PcmFreezeCursor, PcmRoute {
  @override
  Object get routeIdentity => (_routeId(_handle), _routeFormat(_handle));
  PulseOutput._(this._handle, PcmInput input, {bool short = false}) {
    final play = short ? _playShort : _play;
    _result(play(_handle, input.sampleRate, input.channels));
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
  int frozenPrefixBytes(int returnedBytes) => _result(_frozenPrefix(_handle));
  @override
  void pause(bool paused) {
    _result(_pause(_handle, paused ? 1 : 0));
  }

  @override
  void close() => calloc.free(_data);
}
