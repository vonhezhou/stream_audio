import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

import 'decoder.dart';

final _library = DynamicLibrary.open(
  Platform.isLinux
      ? 'libstream_audio_linux.so'
      : File(Platform.resolvedExecutable).parent.uri
            .resolve('stream_audio_opus.dll')
            .toFilePath(),
);
typedef _Create = Pointer<Void> Function(Int32);
typedef _Destroy = Void Function(Pointer<Void>);
final _create = _library.lookupFunction<_Create, Pointer<Void> Function(int)>(
  'sa_opus_create',
);
final _destroy = _library
    .lookupFunction<_Destroy, void Function(Pointer<Void>)>('sa_opus_destroy');
final _decode = _library
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Pointer<Int16>),
      int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Int16>)
    >('sa_opus_decode');
final _oggCreate = _library
    .lookupFunction<_Create, Pointer<Void> Function(int)>('sa_ogg_create');
final _oggDestroy = _library
    .lookupFunction<_Destroy, void Function(Pointer<Void>)>('sa_ogg_destroy');
final _end = _library.lookupFunction<_Destroy, void Function(Pointer<Void>)>(
  'sa_ogg_end',
);
final _feed = _library
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32),
      int Function(Pointer<Void>, Pointer<Uint8>, int)
    >('sa_ogg_feed');
final _poll = _library
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Int16>, Pointer<Int32>),
      int Function(Pointer<Void>, Pointer<Int16>, Pointer<Int32>)
    >('sa_ogg_poll');
final _idle = _library
    .lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'sa_ogg_idle',
    );

bool opusAvailable() {
  try {
    return _library.providesSymbol('sa_opus_decode') &&
        _library.providesSymbol('sa_ogg_idle');
  } on ArgumentError {
    return false;
  }
}

// 每个 48 kHz Opus 包最多 120 ms，输出块只在完全提交后复用。
const _samples = 5760 * 2;
const _failure = AudioException('nativeFailure', 'Cannot create Opus decoder');

final class OpusDecoder implements PacketDecoder {
  OpusDecoder(this.channels) : _handle = _create(channels) {
    if (_handle == nullptr) throw _failure;
  }
  final int channels;
  final Pointer<Void> _handle;
  late final _input = calloc<Uint8>(65536);
  late final _pcm = calloc<Int16>(_samples);
  int _bytes = 0;
  @override
  void push(Uint8List? frame) {
    if (frame == null) return;
    if (frame.length > 65536) {
      throw const AudioException('inputTooLarge', 'Opus packet exceeds 64 KiB');
    }
    _input.asTypedList(frame.length).setAll(0, frame);
    final n = _decode(_handle, _input, frame.length, _pcm);
    if (n <= 0) {
      throw AudioException('malformedInput', 'Invalid Opus packet ($n)');
    }
    _bytes = n * channels * 2;
  }

  @override
  Uint8List? pull() {
    if (_bytes == 0) return null;
    final result = _pcm.cast<Uint8>().asTypedList(_bytes);
    _bytes = 0;
    return result;
  }

  @override
  void close() {
    _destroy(_handle);
    calloc.free(_input);
    calloc.free(_pcm);
  }
}

Never _oggError(int status) {
  final code = switch (status) {
    -2 => 'malformedInput',
    -3 => 'unsupportedFormat',
    -4 => 'inputTooLarge',
    -5 => 'cancelled',
    _ => 'nativeFailure',
  };
  throw AudioException(code, 'Ogg Opus stream failed ($status)');
}

final class OggDecoder {
  OggDecoder(this.limits) {
    if (limits.inputCapacityBytes < 8192) {
      throw const AudioException(
        'invalidInput',
        'Ogg requires at least 8192 bytes',
      );
    }
    _handle = _oggCreate(limits.inputCapacityBytes);
    if (_handle == nullptr) throw _failure;
  }
  final AudioBufferLimits limits;
  late final Pointer<Void> _handle;
  Pointer<Uint8>? _input;
  late final _pcm = calloc<Int16>(_samples);
  late final _channels = calloc<Int32>();
  int _offset = 0;
  bool _pending = false;
  int get channels => _channels.value;
  bool done = false;
  bool get needsPoll => !done && (_pending || _idle(_handle) == 0);

  bool accept(Object batch) {
    if (batch is! Uint8List) {
      throw const AudioException('invalidInput', 'Ogg requires bytes');
    }
    if (batch.length > limits.maxWriteBytes) {
      throw const AudioException('inputTooLarge', 'Ogg batch exceeds limit');
    }
    final input = _input ??= calloc<Uint8>(8192);
    while (_offset < batch.length) {
      final n = min(8192, batch.length - _offset);
      input.asTypedList(n).setRange(0, n, batch, _offset);
      final accepted = _feed(_handle, input, n);
      if (accepted < 0) _oggError(accepted);
      _offset += accepted;
      if (accepted < n) {
        _pending = true;
        return false;
      }
    }
    _pending = false;
    _offset = 0;
    return true;
  }

  void end() => _end(_handle);

  Uint8List? pull() {
    final n = _poll(_handle, _pcm, _channels);
    if (n == -1) done = true;
    if (n < -1) _oggError(n);
    return n > 0 ? _pcm.cast<Uint8>().asTypedList(n * channels * 2) : null;
  }

  void close() {
    // destroy 同时唤醒等待输入和等待输出槽的线程，join 后才能释放 FFI 缓冲。
    _oggDestroy(_handle);
    if (_input != null) calloc.free(_input!);
    calloc.free(_pcm);
    calloc.free(_channels);
  }
}
