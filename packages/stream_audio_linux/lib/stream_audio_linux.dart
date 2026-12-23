import 'dart:isolate';

import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'src/pulse_output.dart';

void _entry(SendPort port) {
  final session = PulseSession();
  runConfiguredWorker(port, session.openConfigured, session.watch);
}

final class StreamAudioLinux extends DesktopAudio {
  StreamAudioLinux() : super('linux', _entry, PulseSession.available);
  static void registerWith() {
    StreamAudioPlatform.instance = StreamAudioLinux();
  }
}
