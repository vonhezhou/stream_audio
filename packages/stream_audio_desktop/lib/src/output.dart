import 'dart:typed_data';

abstract interface class PcmOutput {
  void submit(Uint8List bytes);
  int collect();
  void pause(bool paused);
  void close();
}
