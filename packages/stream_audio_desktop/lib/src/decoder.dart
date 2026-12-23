import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

import 'framer.dart';

// macOS 验证工具用 Linux 的 C 适配器和本机 FFmpeg，设备输出由测试宿主提供。
DynamicLibrary openCodecLibrary(String windowsName) {
  if (Platform.isMacOS &&
      const bool.hasEnvironment('STREAM_AUDIO_DESKTOP_TEST_LIBRARY')) {
    return DynamicLibrary.open(
      const String.fromEnvironment('STREAM_AUDIO_DESKTOP_TEST_LIBRARY'),
    );
  }
  return DynamicLibrary.open(
    Platform.isLinux
        ? 'libstream_audio_linux.so'
        : File(Platform.resolvedExecutable).parent.uri
              .resolve(windowsName)
              .toFilePath(),
  );
}

final _library = openCodecLibrary('stream_audio_decoder.dll');
final _probe = _library.lookupFunction<Int32 Function(), int Function()>(
  'sa_codecs',
);
final _open = _library
    .lookupFunction<
      Int32 Function(Pointer<Pointer<Void>>, Int32, Uint32, Uint32, Uint32),
      int Function(Pointer<Pointer<Void>>, int, int, int, int)
    >('sa_open');
final _push = _library
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32),
      int Function(Pointer<Void>, Pointer<Uint8>, int)
    >('sa_push');
final _pull = _library
    .lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>),
      int Function(Pointer<Void>, Pointer<Uint8>)
    >('sa_pull');
final _close = _library
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'sa_close',
    );

int codecs() {
  try {
    final mask = _probe();
    return mask < 0 ? 0 : mask;
  } on ArgumentError {
    // Windows N 可能缺少 Media Foundation，PCM 仍可使用。
    return 0;
  }
}

void _check(int hr, String operation) {
  if (hr < 0) {
    if (!Platform.isWindows) {
      throw AudioException(
        hr == -2
            ? 'unsupportedFormat'
            : hr == -3
            ? 'malformedInput'
            : 'nativeFailure',
        'FFmpeg $operation failed ($hr)',
      );
    }
    final hex = hr.toUnsigned(32).toRadixString(16);
    throw AudioException(
      operation == 'open' || hex == 'c00d36b4'
          ? 'unsupportedFormat'
          : 'nativeFailure',
      'Media Foundation $operation failed (0x$hex)',
    );
  }
}

abstract interface class PacketDecoder {
  void push(Uint8List? frame);
  Uint8List? pull();
  void close();
}

final class Decoder implements PacketDecoder {
  Decoder(Format format) {
    using((arena) {
      final out = arena<Pointer<Void>>();
      _check(
        _open(out, format.asc, format.rate, format.channels, format.bitrate),
        'open',
      );
      _handle = out.value;
    });
  }
  late final Pointer<Void> _handle;
  Pointer<Uint8>? _buffer;

  // push 只在上个 PCM 块已全部消费后发生，输入暂存可复用输出空间。
  @override
  void push(Uint8List? frame) {
    if (frame == null) {
      _check(_push(_handle, nullptr, 0), 'drain');
      return;
    }
    final buffer = _buffer ??= calloc<Uint8>(65536);
    buffer.asTypedList(frame.length).setAll(0, frame);
    _check(_push(_handle, buffer, frame.length), 'input');
  }

  @override
  Uint8List? pull() {
    final size = _pull(_handle, _buffer!);
    _check(size, 'output');
    return size == 0 ? null : _buffer!.asTypedList(size);
  }

  @override
  void close() {
    _close(_handle);
    if (_buffer != null) calloc.free(_buffer!);
  }
}
