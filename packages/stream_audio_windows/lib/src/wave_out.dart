import 'dart:collection';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

abstract interface class PcmOutput {
  void submit(Uint8List bytes);
  int collect();
  void pause(bool paused);
  void close();
}

@Packed(1)
final class _Format extends Struct {
  @Uint16()
  external int tag;
  @Uint16()
  external int channels;
  @Uint32()
  external int rate;
  @Uint32()
  external int byteRate;
  @Uint16()
  external int align;
  @Uint16()
  external int bits;
  @Uint16()
  external int extra;
}

final class _Header extends Struct {
  external Pointer<Uint8> data;
  @Uint32()
  external int length;
  @Uint32()
  external int recorded;
  @UintPtr()
  external int user;
  @Uint32()
  external int flags;
  @Uint32()
  external int loops;
  external Pointer<_Header> next;
  @UintPtr()
  external int reserved;
}

typedef _Handle = Pointer<Void>;
final _dll = DynamicLibrary.open('winmm.dll');
final _open = _dll
    .lookupFunction<
      Uint32 Function(
        Pointer<_Handle>,
        Uint32,
        Pointer<_Format>,
        UintPtr,
        UintPtr,
        Uint32,
      ),
      int Function(Pointer<_Handle>, int, Pointer<_Format>, int, int, int)
    >('waveOutOpen');
final _devices = _dll.lookupFunction<Uint32 Function(), int Function()>(
  'waveOutGetNumDevs',
);
final _prepare = _bufferCall('waveOutPrepareHeader');
final _write = _bufferCall('waveOutWrite');
final _release = _bufferCall('waveOutUnprepareHeader');
final _reset = _control('waveOutReset');
final _close = _control('waveOutClose');
final _pause = _control('waveOutPause');
final _restart = _control('waveOutRestart');

int Function(_Handle, Pointer<_Header>, int) _bufferCall(String name) =>
    _dll.lookupFunction<
      Uint32 Function(_Handle, Pointer<_Header>, Uint32),
      int Function(_Handle, Pointer<_Header>, int)
    >(name);
int Function(_Handle) _control(String name) =>
    _dll.lookupFunction<Uint32 Function(_Handle), int Function(_Handle)>(name);

void _check(int result, String operation) {
  if (result != 0) {
    throw AudioException(
      result == 32 ? 'unsupportedFormat' : 'nativeFailure',
      'waveOut$operation failed (MMRESULT $result)',
    );
  }
}

final class WaveOut implements PcmOutput {
  static bool get available => _devices() > 0;
  WaveOut(PcmInput input) {
    using((arena) {
      final format = arena<_Format>();
      format.ref
        ..tag = 1
        ..channels = input.channels
        ..rate = input.sampleRate
        ..byteRate = input.sampleRate * input.bytesPerFrame
        ..align = input.bytesPerFrame
        ..bits = 16
        ..extra = 0;
      final handle = arena<_Handle>();
      _check(_open(handle, 0xffffffff, format, 0, 0, 0), 'Open');
      _handle = handle.value;
    });
  }
  late final _Handle _handle;
  final _buffers = Queue<Pointer<_Header>>();
  static final _size = sizeOf<_Header>();

  @override
  void submit(Uint8List bytes) {
    // 头和数据共用一块稳定的原生内存，驱动归还前不得释放。
    final block = calloc<Uint8>(_size + bytes.length);
    final header = block.cast<_Header>();
    header.ref
      ..data = block + _size
      ..length = bytes.length;
    header.ref.data.asTypedList(bytes.length).setAll(0, bytes);
    final result = _prepare(_handle, header, _size);
    if (result != 0) {
      calloc.free(block);
      _check(result, 'PrepareHeader');
    }
    _buffers.add(header);
    _check(_write(_handle, header, _size), 'Write');
  }

  @override
  int collect() {
    var bytes = 0;
    while (_buffers.isNotEmpty) {
      final header = _buffers.first;
      if (header.ref.flags & 1 == 0) break; // WHDR_DONE
      _check(_release(_handle, header, _size), 'UnprepareHeader');
      bytes += header.ref.length;
      calloc.free(_buffers.removeFirst());
    }
    return bytes;
  }

  @override
  void pause(bool paused) => _check(
    paused ? _pause(_handle) : _restart(_handle),
    paused ? 'Pause' : 'Restart',
  );

  @override
  void close() {
    final reset = _reset(_handle);
    var error = 0;
    for (final header in _buffers) {
      final result = _release(_handle, header, _size);
      if (result == 0) {
        calloc.free(header);
      } else {
        // 设备异常时宁可保留仍在使用的内存，也不能提前 free。
        error = result;
      }
    }
    _buffers.clear();
    final closed = _close(_handle);
    _check(reset, 'Reset');
    _check(error, 'UnprepareHeader');
    _check(closed, 'Close');
  }
}
