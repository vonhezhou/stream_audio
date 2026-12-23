import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

import 'wave_out.dart';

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
final _reason = _library
    .lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'sa_route_reason',
    );
final _unwatch = _library
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'sa_unwatch',
    );

// 注册后复读默认端点时，原生层也可能直接返回设备失效，尚无异步通知。
AudioException monitorFailure(int hr) {
  final value = hr.toUnsigned(32);
  final code = switch (value) {
    0x88890004 => 'routeChanged', // AUDCLNT_E_DEVICE_INVALIDATED
    0x88890010 => 'mediaServicesReset', // AUDCLNT_E_SERVICE_NOT_RUNNING
    _ => 'nativeFailure',
  };
  return AudioException(
    code,
    'Cannot monitor Windows audio (0x${value.toRadixString(16)})',
  );
}

AudioException _failure(int reason) => switch (reason) {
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
};

// 每个 worker 独占一份当前监听，冻结和异步回调读取同一个原生失效原因。
final class WindowsSession {
  Pointer<Void> _handle = nullptr;

  WaveOut open(PcmInput input) => WaveOut(input, checkRoute);

  void checkRoute() {
    if (_handle == nullptr) {
      throw const AudioException(
        'nativeFailure',
        'Missing Windows audio monitor',
      );
    }
    final reason = _reason(_handle);
    if (reason != 0) throw _failure(reason);
  }

  void Function() watch(void Function(AudioException) onError) {
    final callback = NativeCallable<_Notify>.listener(
      (int reason) => onError(_failure(reason)),
    );
    final out = calloc<Pointer<Void>>();
    try {
      final hr = _watch(callback.nativeFunction, out);
      if (hr < 0) throw monitorFailure(hr);
      _handle = out.value;
      return () {
        // 先等待原生发送线程退出，再撤销回调入口。
        _unwatch(_handle);
        _handle = nullptr;
        callback.close();
      };
    } catch (_) {
      callback.close();
      rethrow;
    } finally {
      calloc.free(out);
    }
  }
}
