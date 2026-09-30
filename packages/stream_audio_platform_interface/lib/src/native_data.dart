import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';

/// Internal payload transport. Only integer tickets cross the message codec.
final class NativeAudioData {
  NativeAudioData(this.owner, {DynamicLibrary? library})
    : _library = library ?? _defaultLibrary;
  final int owner;
  final DynamicLibrary _library;
  static final _defaultLibrary = Platform.isAndroid
      ? DynamicLibrary.open('libstream_audio_opus.so')
      : DynamicLibrary.process();
  late final _allocate = _library
      .lookupFunction<
        Pointer<Uint8> Function(Int32),
        Pointer<Uint8> Function(int)
      >('sa_data_allocate');
  late final _free = _library
      .lookupFunction<
        Void Function(Pointer<Uint8>),
        void Function(Pointer<Uint8>)
      >('sa_data_free');
  late final _publish = _library
      .lookupFunction<
        Int64 Function(Int64, Pointer<Uint8>, Int32),
        int Function(int, Pointer<Uint8>, int)
      >('sa_data_publish');
  late final _drop = _library
      .lookupFunction<Void Function(Int64, Int64), void Function(int, int)>(
        'sa_data_drop',
      );

  /// Copies synchronously, before the application can reuse its input.
  int publish(List<Uint8List> chunks) {
    if (chunks.isEmpty || chunks.length > 1024) {
      throw const AudioException('invalidInput', 'Invalid native payload');
    }
    var size = 0;
    for (final chunk in chunks) {
      if (chunk.isEmpty) {
        throw const AudioException('invalidInput', 'Empty native payload');
      }
      size += chunk.length;
      if (size > 1048576) {
        throw const AudioException(
          'inputTooLarge',
          'Native payload exceeds 1 MiB',
        );
      }
    }
    // Resolve all symbols before allocating so failed lookup cannot leak memory.
    final allocate = _allocate;
    final free = _free;
    final publish = _publish;
    final pointer = allocate(size);
    if (pointer == nullptr) {
      throw const AudioException('nativeFailure', 'Native allocation failed');
    }
    try {
      final target = pointer.asTypedList(size);
      var offset = 0;
      for (final chunk in chunks) {
        target.setRange(offset, offset + chunk.length, chunk);
        offset += chunk.length;
      }
    } catch (_) {
      free(pointer);
      rethrow;
    }
    // Native now owns it even if the player was destroyed during the copy.
    final token = publish(owner, pointer, size);
    if (token == 0) {
      throw const AudioException(
        'inputClosed',
        'Native payload slot unavailable',
      );
    }
    return token;
  }

  void drop(int token) => _drop(owner, token);
}
