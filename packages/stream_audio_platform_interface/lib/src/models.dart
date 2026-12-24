import 'dart:typed_data';

/// Stable machine-readable failure. Native failures use the same codes.
class AudioException implements Exception {
  const AudioException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => 'AudioException($code): $message';
}

sealed class AudioInput {
  const AudioInput();
  Map<String, Object> toMessage();
}

sealed class ByteAudioInput extends AudioInput {
  const ByteAudioInput();
}

/// Signed 16-bit, little-endian, interleaved PCM. Chunks may split frames.
final class PcmInput extends ByteAudioInput {
  PcmInput({required this.sampleRate, required this.channels}) {
    if (sampleRate < 8000 ||
        sampleRate > 192000 ||
        channels < 1 ||
        channels > 2) {
      throw ArgumentError('PCM requires 8000..192000 Hz and 1 or 2 channels');
    }
  }
  final int sampleRate;
  final int channels;
  int get bytesPerFrame => channels * 2;
  @override
  Map<String, Object> toMessage() => {
    'kind': 'pcm',
    'sampleRate': sampleRate,
    'channels': channels,
    'sampleFormat': 's16le',
    'layout': 'interleaved',
  };
}

/// A continuous MP3 stream starting at its beginning, not independent files.
final class Mp3Input extends ByteAudioInput {
  const Mp3Input();
  @override
  Map<String, Object> toMessage() => {'kind': 'mp3'};
}

/// A continuous AAC-LC ADTS byte stream, with arbitrary chunk boundaries.
final class AdtsInput extends ByteAudioInput {
  const AdtsInput();
  @override
  Map<String, Object> toMessage() => {'kind': 'adts'};
}

/// One continuous Ogg Opus logical stream with mono/stereo output.
/// The native libraries may resynchronize or discard damaged/truncated data;
/// playback completion is not an integrity check.
/// Arbitrary byte chunks; native decoding applies pre-skip, gain and end trim.
/// Chaining, multiplexing and metadata packets above 256 KiB are unsupported.
/// 多份独立 Ogg 文件须分别开流；同采样率、声道也不能合并成一个输入流。
final class OggOpusInput extends ByteAudioInput {
  const OggOpusInput();
  @override
  Map<String, Object> toMessage() => {'kind': 'oggOpus'};
}

/// Encoded input whose complete packet boundaries are supplied by the caller.
sealed class PacketAudioInput extends AudioInput {
  const PacketAudioInput();
}

/// Raw Opus packets decoded at 48 kHz. No Ogg/WebM headers, loss concealment,
/// pre-skip or end trimming. The caller supplies every complete packet in order.
final class OpusPacketInput extends PacketAudioInput {
  OpusPacketInput({required this.channels}) {
    if (channels < 1 || channels > 2) {
      throw ArgumentError('Opus requires 1 or 2 output channels');
    }
  }
  final int channels;
  @override
  Map<String, Object> toMessage() => {
    'kind': 'opusPackets',
    'channels': channels,
  };
}

/// Raw AAC-LC access units. ASC is copied; codec validation is native.
/// Native implementations currently accept canonical two-byte ASC, indexed
/// 8–96 kHz, mono/stereo, and 1024-sample frames without extensions.
/// Each packet must be one complete access unit of at most 8192 bytes.
final class AacPacketInput extends PacketAudioInput {
  AacPacketInput({required Uint8List audioSpecificConfig}) {
    if (audioSpecificConfig.length < 2 || audioSpecificConfig.length > 64) {
      throw ArgumentError('ASC must contain 2..64 bytes');
    }
    _asc = Uint8List.fromList(audioSpecificConfig).asUnmodifiableView();
  }
  late final Uint8List _asc;
  Uint8List get audioSpecificConfig => _asc;
  @override
  Map<String, Object> toMessage() => {'kind': 'aacPackets', 'asc': _asc};
}

/// Hard bounds, independently enforced by Dart admission and the native queue.
/// Native decoded capacity includes scheduled (not yet played) audio.
final class AudioBufferLimits {
  AudioBufferLimits({
    this.maxWriteBytes = 65536,
    this.inputCapacityBytes = 262144,
    this.maxPacketsPerWrite = 64,
    int? maxPcmSegments,
    this.decodedCapacity = const Duration(milliseconds: 500),
    this.startupWatermark = const Duration(milliseconds: 60),
    this.resumeWatermark = const Duration(milliseconds: 120),
  }) : maxPcmSegments = maxPcmSegments {
    if (maxWriteBytes < 1 ||
        maxWriteBytes > 1048576 ||
        inputCapacityBytes < maxWriteBytes ||
        inputCapacityBytes > 16777216 ||
        (maxPcmSegments != null &&
            (maxPcmSegments < 2 || maxPcmSegments > 6)) ||
        maxPacketsPerWrite < 1 ||
        maxPacketsPerWrite > 1024 ||
        decodedCapacity <= Duration.zero ||
        decodedCapacity > const Duration(seconds: 5) ||
        startupWatermark < Duration.zero ||
        startupWatermark > decodedCapacity ||
        resumeWatermark < Duration.zero ||
        resumeWatermark > decodedCapacity) {
      throw ArgumentError('Invalid audio buffer bounds or watermarks');
    }
  }
  final int maxWriteBytes;
  final int inputCapacityBytes;
  final int maxPacketsPerWrite;

  /// Fixed raw PCM queue depth (2–6). Omit to adapt to queued duration.
  /// A device may support fewer boundaries. Explicit third-slot prefetch
  /// still permits three when this value is left at two.
  final int? maxPcmSegments;
  final Duration decodedCapacity;
  final Duration startupWatermark;
  final Duration resumeWatermark;
  Map<String, Object> toMessage() => {
    'maxWriteBytes': maxWriteBytes,
    'inputCapacityBytes': inputCapacityBytes,
    'maxPacketsPerWrite': maxPacketsPerWrite,
    'decodedCapacityUs': decodedCapacity.inMicroseconds,
    'startupWatermarkUs': startupWatermark.inMicroseconds,
    'resumeWatermarkUs': resumeWatermark.inMicroseconds,
  };
}

final class AudioStreamConfig {
  AudioStreamConfig({
    required this.input,
    AudioBufferLimits? buffers,
    this.startPaused = false,
  }) : buffers = buffers ?? AudioBufferLimits();
  final AudioInput input;
  final AudioBufferLimits buffers;
  final bool startPaused;
  Map<String, Object> toMessage() => {
    'input': input.toMessage(),
    'buffers': buffers.toMessage(),
    'startPaused': startPaused,
    'audioSessionPolicy': 'external',
  };
}

enum AudioState {
  buffering,
  playing,
  paused,
  draining,
  completed,
  stopped,
  failed,
}

enum AudioOutcome { completed, stopped, failed }

final class AudioResult {
  const AudioResult(this.outcome, {this.error});
  final AudioOutcome outcome;
  final AudioException? error;
}

/// Content position excludes pauses, underruns and silence inserted by output.
final class AudioSnapshot {
  const AudioSnapshot({
    required this.state,
    required this.inputClosed,
    this.position = Duration.zero,
    this.buffered = Duration.zero,
    this.error,
  });
  final AudioState state;
  final bool inputClosed;
  final Duration position;
  final Duration buffered;
  final AudioException? error;
}

/// Internal platform event. Generation is mandatory, even for failures.
final class AudioPlatformEvent {
  const AudioPlatformEvent({
    required this.generation,
    required this.state,
    this.position = Duration.zero,
    this.buffered = Duration.zero,
    this.error,
    this.connectionLost = false,
    this.pcmInputNeededAtBytes,
  });

  /// A terminal failure can invalidate the connection and report its last cursor together.
  final bool connectionLost;

  /// Absolute source byte boundary waiting for more PCM or final EOF.
  /// This is not a playback acknowledgement. Null for ordinary outputs.
  final int? pcmInputNeededAtBytes;
  final int generation;
  final AudioState state;
  final Duration position;
  final Duration buffered;
  final AudioException? error;
}
