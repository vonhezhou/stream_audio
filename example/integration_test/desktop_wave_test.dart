import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_linux/src/pulse_output.dart';
import 'package:stream_audio_windows/src/route.dart';

import 'support/desktop_wave.dart';

class DesktopWaveBackend extends DesktopAudio {
  DesktopWaveBackend(SendPort report, bool pulse)
    : super(Platform.operatingSystem, (port) {
        if (pulse) {
          final session = PulseSession();
          runWorker(
            port,
            (input) => RecordingOutput(session.open(input), report),
            session.watch,
          );
        } else if (Platform.isWindows) {
          final session = WindowsSession();
          runWorker(
            port,
            (input) => RecordingOutput(session.open(input), report),
            session.watch,
            checkRoute: session.checkRoute,
          );
        } else {
          throw UnsupportedError(Platform.operatingSystem);
        }
      }, () => true);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (!Platform.isLinux && !Platform.isWindows) return;
  desktopWaveTests(pulse: Platform.isLinux);
}

void desktopWaveTests({required bool pulse}) {
  DesktopWave wave() =>
      DesktopWave((report) => DesktopWaveBackend(report, pulse));
  Future<Uint8List> load(String name) async =>
      Uint8List.sublistView(await rootBundle.load('assets/audio/$name'));

  testWidgets('withdraw a submitted Ogg successor during playback', (_) async {
    await wave().compareWithdrawal(load);
  });
  testWidgets('desktop submits exact PCM across frame 11999', (_) async {
    await wave().comparePcm();
  });
  for (final (a, b) in desktopPairs) {
    testWidgets('desktop submits independent PCM for ${a.$2} + ${b.$2}', (
      _,
    ) async {
      await wave().compare(a, b, load);
    });
  }
}
