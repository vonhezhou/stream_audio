import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

final class ResamplerBindings {
  ResamplerBindings(this.lib);
  final DynamicLibrary lib;
  late final open = lib
      .lookupFunction<
        Pointer<Void> Function(Int32),
        Pointer<Void> Function(int)
      >('sa_resample_open_rate');
  late final release = lib
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('sa_resample_close');
  late final step = lib
      .lookupFunction<
        Int32 Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Int32,
          Pointer<Uint8>,
          Int32,
        ),
        int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Uint8>, int)
      >('sa_resample_step');
}

// 每个完整相位周期对应整数个源帧和目标帧。启动容量按逐帧输入实测。
enum Conversion {
  from48(48000, 160, 147, 37),
  from32(32000, 320, 441, 33);

  const Conversion(this.rate, this.source, this.target, this.minimum);
  final int rate, source, target, minimum;
  int get historyFrames => source - 1 + 64;
  int consumed(int frames) => frames * source ~/ target;
  int duration(int frames) => (frames * target + source - 1) ~/ source;
}

PcmOutput openResampled(
  PcmInput source,
  AudioBufferLimits limits,
  PcmOutput Function(PcmInput) openDevice,
  PcmOutput Function(PcmOutput, int, Conversion) wrap,
) {
  final capacity =
      limits.decodedCapacity.inMicroseconds * source.sampleRate ~/ 1000000;
  final conversion = switch (source.sampleRate) {
    48000 => Conversion.from48,
    32000 => Conversion.from32,
    _ => null,
  };
  if (conversion == null ||
      capacity < conversion.minimum ||
      (source.channels != 1 && source.channels != 2)) {
    return openDevice(source);
  }
  final sink = openDevice(PcmInput(sampleRate: 44100, channels: 2));
  try {
    return wrap(sink, capacity, conversion);
  } catch (_) {
    sink.close();
    rethrow;
  }
}

// 同一段保留前缀的撤销恢复。起点按完整相位周期对齐，保留至少
// 64 帧滤波器上下文；靠近流头时从零开始。前瞻之外最多再存 223 或 383 帧。
final class PhaseHistory {
  PhaseHistory(int capacity, [this.conversion = Conversion.from48])
    : ring = Uint8List((capacity + conversion.historyFrames) * 4);
  final Conversion conversion;
  final Uint8List ring;
  int written = 0;

  void append(Uint8List bytes) {
    if (bytes.length > ring.length) throw StateError('Oversized history write');
    final start = written % ring.length;
    final first = bytes.length.clamp(0, ring.length - start);
    ring.setRange(start, start + first, bytes);
    ring.setRange(0, bytes.length - first, bytes, first);
    written += bytes.length;
  }

  (Uint8List, int) snapshot(int source, int target) {
    final cycles = source < 64 ? 0 : (source - 64) ~/ conversion.source;
    final origin = cycles * conversion.source;
    if (written - origin * 4 > ring.length ||
        source * 4 > written ||
        source != conversion.consumed(target)) {
      throw StateError('Invalid phase window');
    }
    final prefix = Uint8List((source - origin) * 4);
    final start = origin * 4 % ring.length;
    final first = prefix.length.clamp(0, ring.length - start);
    prefix.setRange(0, first, ring, start);
    prefix.setRange(first, prefix.length, ring);
    return (prefix, target - cycles * conversion.target);
  }
}

// 只在一个输出代内持有转换器，按累计目标帧换算回执。预热数据
// 不占用新代的源帧预算，也不能计入新代的设备进度。
base class ResampledOutput implements PcmLookahead, PcmPhaseOutput, PcmRoute {
  final ResamplerBindings bindings;
  final PcmOutput device;
  final PhaseHistory? history;
  final Conversion conversion;
  final int sourceFrameBytes;
  final Pointer<Void> handle;
  late final Pointer<Uint8> input;
  late final Pointer<Uint8> output;
  @override
  Object? get routeIdentity =>
      device is PcmRoute ? (device as PcmRoute).routeIdentity : null;

  ResampledOutput(
    this.bindings,
    this.device, {
    this.conversion = Conversion.from48,
    int? historyCapacity,
    int channels = 2,
    bool aligned = true,
  }) : history = historyCapacity == null
           ? null
           : PhaseHistory(historyCapacity, conversion),
       sourceFrameBytes = channels * 2,
       handle = bindings.open(conversion.rate) {
    if (handle == nullptr) {
      throw const AudioException(
        'nativeFailure',
        'Cannot initialize PCM conversion',
      );
    }
    try {
      input = calloc<Uint8>(2 * 4096 * 4 + 36);
    } catch (_) {
      bindings.release(handle);
      rethrow;
    }
    output = input + 4096 * 4 + ((-input.address) & 31) + (aligned ? 0 : 4);
  }
  int submitted = 0, returned = 0;
  int emitted = 0, acknowledged = 0;

  int _sourceBase = 0, _targetBase = 0, _discard = 0;

  (Uint8List, int)? _phase;
  int frozenTarget = 0;

  @override
  (Uint8List, int)? savePhase() => _phase;

  @override
  void restore((Uint8List, int) state) {
    final (prefix, target) = state;
    if (submitted != 0 ||
        conversion.consumed(target) * 4 != prefix.length ||
        prefix.length > conversion.historyFrames * 4) {
      throw StateError('Invalid warmup');
    }
    _sourceBase = prefix.length ~/ 4;
    _targetBase = _discard = target;

    if (prefix.isEmpty) return;
    history?.append(prefix);
    input.asTypedList(prefix.length).setAll(0, prefix);
    convert(_sourceBase, 4096);
    if (emitted != 0) throw StateError('Unexpected warmup output');
  }

  int _cursor(int target) =>
      (conversion.consumed(target + _targetBase) - _sourceBase).clamp(
        returned,
        submitted,
      );
  int get pendingFrames =>
      conversion.duration(submitted + _sourceBase) - _targetBase - emitted;

  @override
  void submit(Uint8List bytes) {
    final frames = bytes.length ~/ sourceFrameBytes;
    if (frames == 0 || bytes.length % sourceFrameBytes != 0 || frames > 4096) {
      throw ArgumentError.value(bytes.length);
    }
    // 升采样时限制每次送入的帧数，避免 4096 帧输出暂存区装不下而在转换器内积压。
    if (conversion == Conversion.from32 && frames > 2048) {
      final split = 2048 * sourceFrameBytes;
      submit(Uint8List.sublistView(bytes, 0, split));
      submit(Uint8List.sublistView(bytes, split));
      return;
    }
    // 只在已有的转换暂存区扩展单声道。历史和预热统一保存转换器输入。
    final stereo = input.asTypedList(frames * 4);
    if (sourceFrameBytes == 2) {
      for (int i = 0; i < frames; i++) {
        stereo[i * 4] = stereo[i * 4 + 2] = bytes[i * 2];
        stereo[i * 4 + 1] = stereo[i * 4 + 3] = bytes[i * 2 + 1];
      }
    } else {
      stereo.setAll(0, bytes);
    }
    history?.append(stereo);
    submitted += frames;
    convert(frames, 4096);
  }

  void convert(int frames, int limit) {
    final n = bindings.step(handle, input, frames, output, limit);
    if (n < 0 || n > limit) throw StateError('Invalid conversion: $n');
    final skip = _discard.clamp(0, n);
    _discard -= skip;
    emitted += n - skip;
    final bytes = (output + skip * 4).asTypedList((n - skip) * 4);
    if (bytes.isNotEmpty) deliver(bytes);
  }

  void deliver(Uint8List bytes) {
    // PulseOutput 的暂存区按目标采样率限制为 20 ms。
    for (var offset = 0; offset < bytes.length; offset += 882 * 4) {
      device.submit(
        Uint8List.sublistView(
          bytes,
          offset,
          (offset + 882 * 4).clamp(0, bytes.length),
        ),
      );
    }
  }

  @override
  bool get needsInput =>
      returned < submitted && acknowledged == emitted && !finished;

  @override
  bool get hasPendingTail => !finished && pendingFrames > 0;

  bool finished = false;
  @override
  void finish() {
    if (finished) throw StateError('Duplicate flush');
    finished = true;
    final left = pendingFrames + _discard;
    if (left < 0 || left > 4096) throw StateError('Unexpected tail: $left');

    if (left != 0) convert(0, left);
    if (pendingFrames != 0 || _discard != 0) {
      throw StateError("Incomplete tail");
    }
  }

  @override
  int collect() {
    final delta = device.collect();
    if (delta < 0 || delta % 4 != 0 || acknowledged + delta ~/ 4 > emitted) {
      throw StateError('Invalid device credit: $delta');
    }
    acknowledged += delta ~/ 4;
    final cursor = _cursor(acknowledged);
    final bytes = (cursor - returned) * sourceFrameBytes;
    returned = cursor;
    return bytes;
  }

  @override
  int frozenPrefixBytes(int returnedBytes) {
    final sink = device;
    if (sink is! PcmFreezeCursor) return 0;
    final delta = (sink as PcmFreezeCursor).frozenPrefixBytes(acknowledged * 4);
    if (delta < 0 || delta % 4 != 0 || acknowledged + delta ~/ 4 > emitted) {
      throw StateError('Invalid freeze prefix: $delta');
    }
    final cursor = _cursor(acknowledged + delta ~/ 4);
    final target = frozenTarget = acknowledged + delta ~/ 4;
    _phase = cursor + _sourceBase == conversion.consumed(target + _targetBase)
        ? history?.snapshot(cursor + _sourceBase, target + _targetBase)
        : null;

    return cursor * sourceFrameBytes - returnedBytes;
  }

  @override
  void pause(bool value) => device.pause(value);
  @override
  void close() {
    bindings.release(handle);
    calloc.free(input);
    device.close();
  }
}
