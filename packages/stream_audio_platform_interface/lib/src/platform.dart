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

/// Optional byte-stream extension. A boundary flushes a short PCM tail without
/// closing the device. Freeze returns the consumed frame cursor for cancellation.
abstract interface class PcmSequenceConnection {
  /// False requests a normal EOF, e.g. for a short legacy AudioTrack tail.
  Future<bool> markPcm(int generation);

  /// Consumed frames in this generation after freezing the output.
  /// Must not precede its reported position or exceed submitted frames.
  Future<int> freezePcm(int generation);
}

/// Restart after withdrawal. Check the route for every retained item.
/// Reuse the conversion phase only for uninterrupted audio at the frozen
/// cursor. This includes a boundary after a normally completed predecessor,
/// but excludes starting a successor after withdrawing its predecessor.
abstract interface class PcmResumeConnection implements PcmSequenceConnection {
  Future<void> openResumed(
    int generation,
    AudioStreamConfig config,
    int previousGeneration,
    int frozenFrames, {
    bool continueItem = true,
  });
}

/// Optional capacity for shared PCM outputs that support extra boundaries.
/// Connections without this extension retain the two-stream contract.
abstract interface class PcmBoundaryCapacity implements PcmSequenceConnection {
  int get maxPendingPcmBoundaries;
}

/// One outstanding decoded block per decoder. Only metadata crosses to the
/// application isolate. Acknowledge after the shared output accepts the block.
typedef DecodedBlock = Future<void> Function(PcmInput format, int byteCount);

abstract interface class SequenceDecoderFactory
    implements PcmSequenceConnection {
  bool get supportsDecoding;
  Future<SequenceDecoder> createDecoder(DecodedBlock receive);
}

abstract interface class SequenceDecoder implements AudioConnection {
  /// Copy a range from this decoder's bounded native window to its owner's
  /// physical output. Offsets are relative to this independent file.
  Future<void> submit(int outputGeneration, int offset, int length);
}
