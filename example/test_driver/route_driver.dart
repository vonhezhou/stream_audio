import 'dart:io';

import 'package:integration_test/integration_test_driver.dart';

Future<void> main() => integrationDriver(
  timeout: const Duration(minutes: 4),
  responseDataCallback: (data) async {
    await writeResponseData(
      data,
      destinationDirectory: '../build/validation/m10',
      testOutputFilename: Platform.environment['M10_RESULT_FILE'] ?? 'route',
    );
  },
  writeResponseOnFailure: true,
);
