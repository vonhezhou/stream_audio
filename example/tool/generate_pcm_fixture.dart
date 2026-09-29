import 'dart:io';

import 'package:stream_audio_example/fixtures/pcm_tone.dart';

/// Usage: dart run example/tool/generate_pcm_fixture.dart [output-directory]
void main(List<String> args) {
  final directory = Directory(args.isEmpty ? 'build/fixtures' : args.single)
    ..createSync(recursive: true);
  for (final channels in [1, 2]) {
    final file = File(
      '${directory.path}/tone_24000_${channels}ch_6000frames.s16le',
    );
    file.writeAsBytesSync(pcmTone(channels: channels));
    stdout.writeln(file.path);
  }
}
