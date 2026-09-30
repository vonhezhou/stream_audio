import 'dart:convert';
import 'dart:io';

import 'package:flutter_driver/flutter_driver.dart';
import 'package:integration_test/common.dart';
import 'package:integration_test/integration_test_driver.dart';

Future<void> main() async {
  final driver = await FlutterDriver.connect();
  var passed = false;
  try {
    final before = await driver.serviceClient.getVMTimelineFlags();
    // VM async-track metadata can grow even with the Ring recorder. Memory
    // measurements default to tracing off; opt in only for a tracing comparison.
    final keepTimeline = Platform.environment['MEMORY_KEEP_TIMELINE'] == '1';
    if (!keepTimeline) {
      await driver.serviceClient.setVMTimelineFlags([]);
      await driver.clearTimeline();
    }
    final after = await driver.serviceClient.getVMTimelineFlags();
    final control = {
      'time': DateTime.now().toUtc().toIso8601String(),
      'keepTimeline': keepTimeline,
      'before': before.toJson(),
      'after': after.toJson(),
    };
    stdout.writeln('MEMORY TIMELINE ${jsonEncode(control)}');
    final response = Response.fromJson(
      await driver.requestData(null, timeout: const Duration(hours: 2)),
    );
    await writeResponseData(
      {...?response.data, 'timelineControl': control},
      destinationDirectory: '../build/validation',
      testOutputFilename:
          Platform.environment['MEMORY_RESULT_FILE'] ??
          'm5-memory-driver-response',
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
