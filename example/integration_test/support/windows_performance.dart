import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

// FILETIME 是两个小端 DWORD，按 100 ns 计数。用整进程内核态与用户态时间之和。
typedef _Time = Pointer<Uint64>;
final _kernel = DynamicLibrary.open('kernel32.dll');
final _currentProcess = _kernel
    .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
      'GetCurrentProcess',
    );
final _times = _kernel
    .lookupFunction<
      Int32 Function(Pointer<Void>, _Time, _Time, _Time, _Time),
      int Function(Pointer<Void>, _Time, _Time, _Time, _Time)
    >('GetProcessTimes');

Map<String, dynamic> windowsResources() => using((arena) {
  final times = arena<Uint64>(4);
  if (_times(_currentProcess(), times, times + 1, times + 2, times + 3) == 0) {
    throw StateError('GetProcessTimes failed');
  }
  return {'pid': pid, 'processCpuUs': (times[2] + times[3]) ~/ 10};
});
