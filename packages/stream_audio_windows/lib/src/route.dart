import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

typedef _Notify = Void Function(Int32);
final _library = DynamicLibrary.open(
  File(Platform.resolvedExecutable).parent.uri
      .resolve('stream_audio_route.dll')
      .toFilePath(),
);
final _watch = _library
    .lookupFunction<
      Int32 Function(Pointer<NativeFunction<_Notify>>, Pointer<Pointer<Void>>),
      int Function(Pointer<NativeFunction<_Notify>>, Pointer<Pointer<Void>>)
    >('sa_watch');
final _unwatch = _library
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'sa_unwatch',
    );

typedef WatchOutput = void Function() Function(void Function(AudioException));

void Function() watchOutput(void Function(AudioException) onError) {
  final callback = NativeCallable<_Notify>.listener((int reason) {
    onError(switch (reason) {
      1 => const AudioException(
        'routeChanged',
        'Default output changed or invalidated',
      ),
      3 => const AudioException(
        'mediaServicesReset',
        'Windows audio service shut down',
      ),
      _ => const AudioException(
        'audioInterrupted',
        'Windows audio session disconnected',
      ),
    });
  });
  final out = calloc<Pointer<Void>>();
  try {
    final hr = _watch(callback.nativeFunction, out);
    if (hr < 0) {
      throw AudioException(
        'nativeFailure',
        'Cannot monitor Windows audio (0x${hr.toUnsigned(32).toRadixString(16)})',
      );
    }
    final handle = out.value;
    return () {
      // 先等待原生发送线程退出，再撤销回调入口。
      _unwatch(handle);
      callback.close();
    };
  } catch (_) {
    callback.close();
    rethrow;
  } finally {
    calloc.free(out);
  }
}
