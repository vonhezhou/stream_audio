import 'dart:convert';
import 'dart:io';

import 'package:flutter_driver/flutter_driver.dart';
import 'package:integration_test/common.dart';
import 'package:integration_test/integration_test_driver.dart';

import 'native_trace.dart';

Future<void> main() async {
  final driver = await FlutterDriver.connect();
  var passed = false;
  final heapSnapshots = <Map<String, Object?>>[];
  final traces = <Map<String, Object>>[];
  try {
    final service = driver.serviceClient;
    final isolate = driver.appIsolate.id!;
    final before = await service.getVMTimelineFlags();
    await service.setVMTimelineFlags([]);
    await service.clearVMTimeline();
    final after = await service.getVMTimelineFlags();
    final config = await service.callServiceExtension(
      'ext.stream_audio.performance',
      isolateId: isolate,
      args: {'action': 'configure'},
    );
    if (Platform.environment.containsKey('PERF_NATIVE_TRACE_DIR') &&
        config.json!['platform'] != 'macos') {
      throw StateError('Native trace only supports the local macOS app PID');
    }
    final count = config.json!['runs'] as int;
    for (var i = 0; i < count; i++) {
      await service
          .callServiceExtension(
            'ext.stream_audio.performance',
            isolateId: isolate,
            args: {'action': 'ready', 'index': '$i'},
          )
          .timeout(const Duration(minutes: 1));
      // Current VM implementations populate accumulated fields from the same
      // heap walk as current fields. These are snapshots, not allocation counts.
      // Retain the reset request for comparable observation overhead; no forced GC.
      await service.getAllocationProfile(isolate, reset: true);
      final nativeTrace =
          Platform.environment.containsKey('PERF_NATIVE_TRACE_DIR')
          ? await NativeTrace.start((await service.getVM()).pid!, i)
          : null;
      late final Map<String, dynamic> result;
      try {
        final reply = await service
            .callServiceExtension(
              'ext.stream_audio.performance',
              isolateId: isolate,
              args: {'action': 'run', 'index': '$i'},
            )
            .timeout(const Duration(minutes: 5));
        result = reply.json!;
      } finally {
        if (nativeTrace != null) traces.add(await nativeTrace.stop());
      }
      final profile = await service.getAllocationProfile(isolate);
      final members = profile.members ?? [];
      final top = members.toList()
        ..sort((a, b) => (b.bytesCurrent ?? 0).compareTo(a.bytesCurrent ?? 0));
      heapSnapshots.add({
        'index': i,
        'allocationCountsAvailable': false,
        'memoryUsage': profile.memoryUsage?.toJson(),
        'topLiveClasses': top
            .take(15)
            .map(
              (m) => {
                'name': m.classRef?.name,
                'bytesCurrent': m.bytesCurrent,
                'instancesCurrent': m.instancesCurrent,
              },
            )
            .toList(),
      });
      stdout.writeln('PERFORMANCE ${jsonEncode(result)}');
      if (result.containsKey('error')) break;
    }
    final response = Response.fromJson(
      await driver.requestData(null, timeout: const Duration(minutes: 5)),
    );
    await writeResponseData(
      {
        ...?response.data,
        'timelineControl': {'before': before.toJson(), 'after': after.toJson()},
        'isolateHeapSnapshots': heapSnapshots,
        'nativeTraces': traces,
        'instrumented': traces.isNotEmpty,
      },
      destinationDirectory: '../build/validation/m6',
      testOutputFilename:
          Platform.environment['PERF_RESULT_FILE'] ?? 'performance-response',
    );
    passed = response.allTestsPassed;
    stdout.writeln(
      passed ? 'All tests passed.' : response.formattedFailureDetails,
    );
  } finally {
    await driver.close();
  }
  exit(passed ? 0 : 1);
}
