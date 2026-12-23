import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

import 'output.dart';

abstract interface class Session {
  int get generation;
  bool accept(Object batch);
  void pause(bool value, int now);
  void end(int now);
  bool pump(int now);
  int? delay(int now);
  void notify(
    AudioState state, [
    AudioException? error,
    bool connectionLost = false,
  ]);
  void close();
}

/// 只在输出 isolate 内访问。未提交的 PCM 和设备中的 PCM 共用总预算。
final class Playback implements Session {
  Playback(
    this.generation,
    this.input,
    AudioStreamConfig config,
    this.output,
    this.emit,
  ) : limits = config.buffers,
      paused = config.startPaused {
    final capacity = max(1, frames(limits.decodedCapacity));
    decoded = capacity * input.bytesPerFrame;
    // 整块归还的驱动也要能在下一块播放时补写。容量不足两帧时只能逐帧提交。
    // 转换器占用部分源帧，设备回执还会落后于实际消费。小容量下预留
    // 三块播放余量，让首个四分之一容量回执即可触发下一次提交。
    // 直通短队列也会等待异步时钟，按已确认的块内进度补写。
    _shortDirect =
        output is PcmPartialCredit &&
        limits.decodedCapacity <= const Duration(milliseconds: 40);
    final blocks = output is PcmLookahead || _shortDirect ? 4 : 2;
    final blockFrames = max(1, min(input.sampleRate ~/ 50, capacity ~/ blocks));
    _block = blockFrames * input.bytesPerFrame;
    _pollMs = (blockFrames * 500 ~/ input.sampleRate).clamp(1, 5);
    if (config.input is PcmInput) {
      ring = Uint8List(decoded + limits.inputCapacityBytes);
    } else {
      // 解码 PCM 只在原生缓冲区之间复制，不发送到应用 isolate。
      _storage = calloc<Uint8>(decoded);
      ring = _storage!.asTypedList(decoded);
    }
  }
  Pointer<Uint8>? _storage;
  bool _finished = false;
  bool _flushDecoded = false;
  int? _reportedNeed;
  int get _tailWindow => input.sampleRate ~/ 25 * input.bytesPerFrame;

  PcmLookahead? get _sealedOutput {
    final sink = output;
    if (sink is! PcmLookahead ||
        paused ||
        eof ||
        length != 0 ||
        _boundaries.isEmpty ||
        _boundaries.last != played + scheduled) {
      return null;
    }
    return sink;
  }

  int? get _neededAt {
    final sink = _sealedOutput;
    if (sink == null) return null;
    // 等到设备排空才通知，最后几个样本会落在服务端填充的静音之后。
    return sink.needsInput || (scheduled <= _tailWindow && sink.hasPendingTail)
        ? _boundaries.last
        : null;
  }

  bool get _needsInput =>
      output is PcmLookahead && (output as PcmLookahead).needsInput;
  bool get _waitingForSource =>
      !draining && _boundaries.isEmpty && scheduled < decoded && _needsInput;

  int get free => ring.length - length - scheduled;

  @override
  void close() {
    try {
      output.close();
    } finally {
      if (_storage != null) calloc.free(_storage!);
    }
  }

  // 播放回执在 pump 开头采样，后续的解码、补写与调度停顿也占用播放余量。
  // 仅在仍有排队音频且本轮收到回执时追赶，停滞时保持原轮询周期。
  int remainingDelay(int delay, int previousPlayed, int elapsedUs) {
    if (output is! PcmLookahead ||
        paused ||
        scheduled == 0 ||
        played == previousPlayed) {
      return delay;
    }
    return (delay - elapsedUs ~/ 1000).clamp(0, delay);
  }

  @override
  int? delay(int now, {bool refill = false}) {
    // 小容量时每半块检查一次，给受阻的解码写入也留出补写时间。
    // 驱动停滞或只剩设备排空时恢复常规轮询。
    final cadence = now - progress < 40 && (!eof || length > 0) ? _pollMs : 5;
    // 服务端读位置可能落后一次异步查询。临近末段通知时及时复查，
    // 不提前封口，也不在通知已发出或设备停滞后持续高频轮询。
    final sink = _sealedOutput;
    if (sink != null &&
        scheduled > _tailWindow &&
        scheduled <= 2 * _tailWindow &&
        now - progress < 40 &&
        !sink.needsInput &&
        sink.hasPendingTail) {
      return 1;
    }
    // 后继很短时，及时确认首段结束，给下一次写入留时间。
    // 设备不再推进时回到常规轮询，仍只按实际归还的帧释放名额。
    if (!paused &&
        scheduled > 0 &&
        _boundaries.length >= 2 &&
        now - progress < 40) {
      final window = input.sampleRate * input.bytesPerFrame ~/ 25;
      if (_boundaries.last - _boundaries.first <=
              window * (_boundaries.length - 1) &&
          _boundaries.first - played <= window) {
        if (_boundaries.length == 2) return 1;
        // 只计算首段之后已交给设备的帧。软件队列中的后继不能抵御线程调度延迟。
        final submitted = played + scheduled - _boundaries.first;
        return Platform.isLinux && submitted >= window ? 8 : cadence;
      }
    }
    // 设备仍有余量时最多等一个输出块，不超过已提交时长的 1/4。
    // Windows 仅对压缩流合并检查，解码工作量达到单轮上限时仍快速继续。
    final paced =
        Platform.isLinux || (Platform.isWindows && _storage != null && !refill);
    if (paced && !paused && scheduled > 0 && !_waitingForSource) {
      final queuedMs =
          scheduled ~/ input.bytesPerFrame * 1000 ~/ input.sampleRate;
      // 短直通队列的一整块就是容量的四分之一。异步读位置可能要到
      // 下轮才返回，按半块间隔复查，避免等完一整块才发起查询。
      if (queuedMs >= 20) {
        return _shortDirect ? cadence : min(20, queuedMs ~/ 4);
      }
    }
    if (refill) return 1;
    if (!paused && scheduled > 0 && !_waitingForSource) return cadence;
    if (reportedBytes != length + scheduled) {
      return max(1, 100 - (now - lastUpdate));
    }
    return null;
  }

  @override
  final int generation;
  final PcmInput input;
  final AudioBufferLimits limits;
  final PcmOutput output;
  final void Function(AudioPlatformEvent) emit;
  late final int decoded;
  late final bool _shortDirect;
  late final int _block, _pollMs;
  late final Uint8List ring;
  int head = 0, length = 0, scheduled = 0, played = 0;
  static const maxBoundaries = 3;
  final _boundaries = <int>[];
  void markPcm(int now) {
    if (eof ||
        _storage != null ||
        length % input.bytesPerFrame != 0 ||
        _boundaries.length >= maxBoundaries) {
      throw const AudioException('invalidInput', 'Invalid PCM boundary');
    }
    if (_boundaries.isEmpty && (scheduled == 0 || _waitingForSource)) {
      progress = now;
    }
    _boundaries.add(played + scheduled + length);
  }

  int freezePcm(int now) {
    pause(true, now);
    pump(now);
    final frame = input.bytesPerFrame;
    // 冻结后将销毁设备。块内位置只用于恢复，不提前归还驱动仍持有的字节。
    // 暂停预排时数据可能全在软件缓冲区，仍需让设备复核路由再允许补播。
    if ((scheduled > 0 || length > 0) && output is PcmFreezeCursor) {
      final prefix = (output as PcmFreezeCursor).frozenPrefixBytes(played);
      if (prefix > 0 && prefix <= scheduled && prefix % frame == 0) {
        return (played + prefix) ~/ frame;
      }
    }
    return played ~/ frame;
  }

  bool draining = false;
  bool paused, eof = false, running = false, started = false;
  AudioState? last;
  int reportedBytes = 0;
  int lastUpdate = -100, progress = 0;
  int frames(Duration d) => d.inMicroseconds * input.sampleRate ~/ 1000000;
  Duration duration(int bytes) => Duration(
    microseconds: bytes ~/ input.bytesPerFrame * 1000000 ~/ input.sampleRate,
  );

  @override
  bool accept(Object data) {
    if (data is DecodedWrite) {
      final count = min(
        data.bytes.length - data.offset,
        max(0, decoded - length - scheduled),
      );
      if (count > 0) {
        // 设备回收前后可能各接收一次。以已提交位置判断段界，
        // 避免第二批覆盖首批的补写标记，导致短块再等一轮回收。
        _flushDecoded =
            (_boundaries.isNotEmpty &&
                _boundaries.last == played + scheduled) ||
            (data.offset > 0 && data.offset + count == data.bytes.length);
        _copy(
          Uint8List.sublistView(data.bytes, data.offset, data.offset + count),
        );
        data.offset += count;
      }
      return data.offset == data.bytes.length;
    }
    if (data is! Uint8List) {
      throw const AudioException('invalidInput', 'PCM requires bytes');
    }
    if (eof) throw const AudioException('inputClosed', 'Input closed');
    if (_storage == null && data.length > limits.maxWriteBytes) {
      throw const AudioException('inputTooLarge', 'Write exceeds limit');
    }
    if (length + scheduled + data.length > ring.length) return false;
    _copy(data);
    _flushDecoded = false;
    return true;
  }

  void _copy(Uint8List data) {
    final tail = (head + length) % ring.length;
    final first = min(data.length, ring.length - tail);
    ring.setRange(tail, tail + first, data);
    ring.setRange(0, data.length - first, data, first);
    length += data.length;
  }

  @override
  void end(int now) {
    if (length % input.bytesPerFrame != 0) {
      throw const AudioException('truncatedInput', 'Incomplete PCM frame');
    }
    eof = true;
    beginDrain(now);
  }

  // 压缩流关闭输入后即监测设备进度，只有解码器也排空后才允许完成。
  void beginDrain(int now) {
    if (!draining && (scheduled == 0 || _waitingForSource)) progress = now;
    draining = true;
  }

  @override
  void pause(bool value, int now) {
    if (value == paused) return;
    if (started) output.pause(value);
    paused = value;
    progress = now;
  }

  @override
  bool pump(int now, {void Function(int now)? afterCollect}) {
    final returned = output.collect();
    scheduled -= returned;
    played += returned;
    if (returned > 0) progress = now;
    while (_boundaries.isNotEmpty && played >= _boundaries.first) {
      _boundaries.removeAt(0);
      last = null;
    }
    afterCollect?.call(now);
    final frame = input.bytesPerFrame;
    final available = length ~/ frame * frame;
    if (scheduled == 0 && available == 0) running = false;
    final watermark = started
        ? limits.resumeWatermark
        : limits.startupWatermark;
    if (!paused &&
        available > 0 &&
        (running ||
            draining ||
            _boundaries.isNotEmpty ||
            available >= frames(watermark) * frame)) {
      // 写入可能在段末或 EOF 前已被设备背压阻塞。空队列重新提交时
      // 才开启新一轮计时，不能把上游断供计入，也不能用追加写入延长等待。
      if (scheduled == 0 || _waitingForSource) progress = now;
      running = started = true;
      // 小写入先合并，避免逐帧占用驱动队列。空队列和 EOF 允许短块。
      final block = _block;
      // 同一轮已就绪的前瞻数据可一起送入转换器，仍按原块大小判断
      // 是否等待短写，避免跨轮累积。普通驱动继续按整块回收要求拆分。
      final batch = output is PcmLookahead
          ? input.sampleRate ~/ 50 * frame
          : block;
      while (length >= frame && scheduled < decoded) {
        final count = min(
          min(batch, decoded - scheduled),
          length ~/ frame * frame,
        );
        final submitted = played + scheduled;
        final target = _boundaries.firstWhere(
          (end) => end > submitted,
          orElse: () => 0,
        );
        // 前瞻占用部分源帧。队列满时，设备的整批回执换算回源帧
        // 可能反复差几个样本才凑满一块，先交付至少半块的积压。
        // 短队列及时交付段界首批和解码余帧，原始 PCM 仍按原策略合并。
        final refill =
            output is PcmLookahead &&
            ((_flushDecoded && scheduled <= _tailWindow) ||
                (length + scheduled >= decoded && count * 2 >= block));
        if (!eof &&
            !refill &&
            target == 0 &&
            scheduled > 0 &&
            count < block &&
            !_needsInput) {
          // 后继未封口时也保留合并，避免下一块迟到时把接缝静音移入句内。
          break;
        }
        final contiguous = min(count, ring.length - head);
        if (_storage != null || contiguous == count) {
          output.submit(Uint8List.sublistView(ring, head, head + contiguous));
          // 解码环按整帧分配。跨界的后半块已凑齐，不能再次等待合并。
          if (contiguous < count) {
            output.submit(Uint8List.sublistView(ring, 0, count - contiguous));
          }
        } else {
          // 原始 PCM 的输入容量可能不是整帧，跨界处必须拼成完整帧。
          final data = Uint8List(count);
          data.setRange(0, contiguous, ring, head);
          data.setRange(contiguous, count, ring);
          output.submit(data);
        }
        head = (head + count) % ring.length;
        length -= count;
        scheduled += count;
      }
    }
    if (eof && !paused && length == 0 && !_finished && output is PcmLookahead) {
      (output as PcmLookahead).finish();
      _finished = true;
    }
    final done = eof && length + scheduled == 0;
    if (!done &&
        (scheduled > 0 || draining || _boundaries.isNotEmpty) &&
        !paused &&
        now - progress >= 10000 &&
        !_waitingForSource) {
      throw const AudioException(
        'outputStalled',
        'No PCM buffer returned for 10 seconds',
      );
    }
    final state = done
        ? AudioState.completed
        : paused
        ? AudioState.paused
        : draining
        ? AudioState.draining
        : running
        ? AudioState.playing
        : AudioState.buffering;
    if (!done &&
        (state != last ||
            now - lastUpdate >= 100 ||
            _reportedNeed != _neededAt)) {
      _reportedNeed = _neededAt;
      last = state;
      lastUpdate = now;
      reportedBytes = length + scheduled;
      notify(state);
    }
    return done;
  }

  @override
  void notify(
    AudioState state, [
    AudioException? error,
    bool connectionLost = false,
  ]) {
    emit(
      AudioPlatformEvent(
        generation: generation,
        state: state,
        position: duration(played),
        buffered: error == null ? duration(length + scheduled) : Duration.zero,
        error: error,
        connectionLost: connectionLost,
        pcmInputNeededAtBytes: error == null ? _neededAt : null,
      ),
    );
  }
}

final class DecodedWrite {
  DecodedWrite(this.bytes);
  final Uint8List bytes;
  int offset = 0;
}
