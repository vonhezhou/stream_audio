import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_platform_interface/src/native_data.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

void main() {
  final path = Platform.environment['STREAM_AUDIO_DATA_TEST_LIBRARY'];
  test(
    'production FFI copy owns packet contents and publishes one bounded slot',
    () {
      final library = DynamicLibrary.open(path!);
      final create = library.lookupFunction<Int64 Function(), int Function()>(
        'sa_data_owner_create',
      );
      final destroy = library
          .lookupFunction<Void Function(Int64), void Function(int)>(
            'sa_data_owner_destroy',
          );
      final allocate = library
          .lookupFunction<
            Pointer<Uint8> Function(Int32),
            Pointer<Uint8> Function(int)
          >('sa_data_allocate');
      final free = library
          .lookupFunction<
            Void Function(Pointer<Uint8>),
            void Function(Pointer<Uint8>)
          >('sa_data_free');
      final take = library
          .lookupFunction<
            Pointer<Uint8> Function(Int64, Int64, Pointer<Int32>),
            Pointer<Uint8> Function(int, int, Pointer<Int32>)
          >('sa_data_take');
      final owner = create();
      final data = NativeAudioData(owner, library: library);
      final size = allocate(4).cast<Int32>();
      try {
        final first = Uint8List.fromList([1, 2]);
        final chunks = [
          first,
          Uint8List.fromList([3]),
        ];
        final token = data.publish(chunks);
        first.fillRange(0, 2, 99);
        chunks.clear();
        expect(
          () => data.publish([Uint8List(1)]),
          throwsA(isA<AudioException>()),
        );
        final pointer = take(owner, token, size);
        expect(pointer, isNot(nullptr));
        try {
          expect(size.value, 3);
          expect(pointer.asTypedList(3), [1, 2, 3]);
        } finally {
          free(pointer);
        }
        data.drop(token);
        for (final invalid in <List<Uint8List>>[
          [],
          [Uint8List(0)],
          [Uint8List(1048577)],
          List.generate(1025, (_) => Uint8List(1)),
        ]) {
          expect(() => data.publish(invalid), throwsA(isA<AudioException>()));
        }
        final pending = data.publish([Uint8List(1048576)]);
        destroy(owner);
        data.drop(pending);
        expect(
          () => data.publish([Uint8List(1)]),
          throwsA(isA<AudioException>()),
        );
      } finally {
        free(size.cast<Uint8>());
        destroy(owner);
      }
    },
    skip: path == null
        ? 'Run tool/m8/check_data.py and set STREAM_AUDIO_DATA_TEST_LIBRARY'
        : false,
  );
}
