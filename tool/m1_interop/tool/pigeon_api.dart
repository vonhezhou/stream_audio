import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/pigeon_api.dart',
    swiftOut: 'build/pigeon/Probe.swift',
    swiftOptions: SwiftOptions(useFfi: true, ffiModuleName: 'PigeonProbe'),
  ),
)
@HostApi()
abstract class ProbeApi {
  int checksum(Uint8List bytes);
}
