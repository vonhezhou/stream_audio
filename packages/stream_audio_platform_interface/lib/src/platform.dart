import 'dart:typed_data';

import 'method_channel_connection.dart';
import 'models.dart';
import 'capabilities.dart';

/// Platform seam; applications use StreamAudioPlayer instead.
abstract class StreamAudioPlatform {
  static StreamAudioPlatform instance = MethodChannelStreamAudioPlatform();
  Future<AudioConnection> create();

  /// Backends must report their own capabilities instead of inheriting another
  /// platform's codec list. Older/custom backends fail explicitly.
  Future<AudioCapabilities> capabilities() async => throw const AudioException(
    'unsupportedOperation',
    'This backend does not expose capabilities',
  );
}

/// Per-player connection. create must return only after event delivery is ready.
/// All operations include a generation. Native open is transactional; failures
/// must release partially allocated stream resources. Native stop/dispose must
/// unblock pending writes and acknowledge only after old work is invalidated.
abstract class AudioConnection {
  /// Opt-in: write/writePackets copy all input before returning their Future.
  /// Custom backends default to the public player's defensive Dart copy.
  bool get copiesInputSynchronously => false;
  Stream<AudioPlatformEvent> get events;
  Future<void> open(int generation, AudioStreamConfig config);
  Future<void> write(int generation, Uint8List bytes);
  Future<void> writePackets(int generation, List<Uint8List> packets);
  Future<void> pause(int generation);
  Future<void> resume(int generation);
  Future<void> endInput(int generation);
  Future<void> stop(int generation);
  Future<void> dispose();
}
