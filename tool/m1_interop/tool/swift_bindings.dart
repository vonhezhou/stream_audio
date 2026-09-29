import 'package:ffigen/ffigen.dart';

Future<void> main() async {
  await FfiGenerator(
    input: Input(entryPoints: [Uri.file('build/Probe.h')]),
    output: Output(dart: DartOutput(path: Uri.file('lib/swift_bindings.dart'))),
    objectiveC: const ObjectiveC(),
    visitors: [
      Visitor(
        func: (n) => n.isIncluded = false,
        struct: (n) => n.isIncluded = false,
        union: (n) => n.isIncluded = false,
        enumClass: (n) => n.isIncluded = false,
        global: (n) => n.isIncluded = false,
        macroConstant: (n) => n.isIncluded = false,
        typealias: (n) => n.isIncluded = TypealiasInclude.never,
        objCProtocol: (n) => n.isIncluded = false,
        objCCategory: (n) => n.isIncluded = false,
        objCInterface: (node) {
          node.isIncluded = node.name == 'StreamAudioProbe';
          if (node.name == 'StreamAudioProbe') {
            node.isIncluded = true;
            node.module = 'StreamAudioProbe';
          }
        },
      ),
    ],
  ).generate();
}
