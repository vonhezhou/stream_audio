import 'dart:io';
import 'dart:isolate';

import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'src/route.dart';
import 'src/wave_out.dart';

void _entry(SendPort port) {
  final session = WindowsSession();
  runWorker(
    port,
    session.open,
    Platform.isWindows ? session.watch : null,
    checkRoute: Platform.isWindows ? session.checkRoute : null,
  );
}

final class StreamAudioWindows extends DesktopAudio {
  StreamAudioWindows() : super('windows', _entry, () => WaveOut.available);
  static void registerWith() {
    StreamAudioPlatform.instance = StreamAudioWindows();
  }
}
