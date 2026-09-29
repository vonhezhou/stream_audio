import 'dart:io';

import 'package:jnigen/jnigen.dart';

Future<void> main() async {
  await JniGenerator(
    input: Input(
      classes: ['dev.streamaudio.probe.StreamAudioProbe'],
      classPath: [
        Uri.directory('native/build/classes/kotlin/main/'),
        ...Directory('native/build/runtime')
            .listSync()
            .whereType<File>()
            .map((f) => f.uri),
      ],
    ),
    output: Output(
      dart: DartOutput(
        path: Uri.file('lib/kotlin_bindings.dart'),
        structure: OutputStructure.singleFile,
      ),
    ),
  ).generate();
}
