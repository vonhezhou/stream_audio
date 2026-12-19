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
  void notify(AudioState state, [AudioException? error]);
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
    decoded = max(1, frames(limits.decodedCapacity)) * input.bytesPerFrame;
    if (config.input is PcmInput) {
      ring = Uint8List(decoded + limits.inputCapacityBytes);
    } else {
      // 解码 PCM 只在原生缓冲区之间复制，不发送到应用 isolate。
      _storage = calloc<Uint8>(decoded);
      ring = _storage!.asTypedList(decoded);
    }
  }
  Pointer<Uint8>? _storage;
  int get free => ring.length - length - scheduled;

  @override
  void close() {
    try {
      output.close();
    } finally {
      if (_storage != null) calloc.free(_storage!);
    }
  }

  @override
  int? delay(int now, {bool refill = false}) {
    // 设备仍有余量时最多等一个输出块，不超过已提交时长的 1/4。
    // Windows 仅对压缩流合并检查，解码工作量达到单轮上限时仍快速继续。
    final paced =
        Platform.isLinux || (Platform.isWindows && _storage != null && !refill);
    if (paced && !paused && scheduled > 0) {
      final queuedMs =
          scheduled ~/ input.bytesPerFrame * 1000 ~/ input.sampleRate;
      if (queuedMs >= 20) return min(20, queuedMs ~/ 4);
    }
    if (refill) return 1;
    if (!paused && scheduled > 0) return 5;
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
  late final Uint8List ring;
  int head = 0, length = 0, scheduled = 0, played = 0;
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
    if (data is! Uint8List) {
      throw const AudioException('invalidInput', 'PCM requires bytes');
    }
    if (eof) throw const AudioException('inputClosed', 'Input closed');
    if (_storage == null && data.length > limits.maxWriteBytes) {
      throw const AudioException('inputTooLarge', 'Write exceeds limit');
    }
    if (length + scheduled + data.length > ring.length) return false;
    final tail = (head + length) % ring.length;
    final first = min(data.length, ring.length - tail);
    ring.setRange(tail, tail + first, data);
    ring.setRange(0, data.length - first, data, first);
    length += data.length;
    return true;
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
    if (!draining) progress = now;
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
    afterCollect?.call(now);
    final frame = input.bytesPerFrame;
    final available = length ~/ frame * frame;
    if (scheduled == 0 && available == 0) running = false;
    final watermark = started
        ? limits.resumeWatermark
        : limits.startupWatermark;
    if (!paused &&
        available > 0 &&
        (running || draining || available >= frames(watermark) * frame)) {
      running = started = true;
      // 小写入先合并，避免逐帧占用驱动队列。空队列和 EOF 允许短块。
      final block = min(decoded, max(1, input.sampleRate ~/ 50) * frame);
      while (length >= frame && scheduled < decoded) {
        final count = min(
          min(block, decoded - scheduled),
          length ~/ frame * frame,
        );
        if (!eof && scheduled > 0 && count < block) break;
        final contiguous = min(count, ring.length - head);
        if (_storage != null || contiguous == count) {
          output.submit(Uint8List.sublistView(ring, head, head + contiguous));
          head = (head + contiguous) % ring.length;
          length -= contiguous;
          scheduled += contiguous;
        } else {
          // 原始 PCM 的输入容量可能不是整帧，跨界处必须拼成完整帧。
          final data = Uint8List(count);
          data.setRange(0, contiguous, ring, head);
          data.setRange(contiguous, count, ring);
          output.submit(data);
          head = count - contiguous;
          length -= count;
          scheduled += count;
        }
      }
    }
    final done = eof && length + scheduled == 0;
    if (!done && draining && !paused && now - progress >= 10000) {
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
    if (!done && (state != last || now - lastUpdate >= 100)) {
      last = state;
      lastUpdate = now;
      reportedBytes = length + scheduled;
      notify(state);
    }
    return done;
  }

  @override
  void notify(AudioState state, [AudioException? error]) {
    emit(
      AudioPlatformEvent(
        generation: generation,
        state: state,
        position: duration(played),
        buffered: error == null ? duration(length + scheduled) : Duration.zero,
        error: error,
      ),
    );
  }
}
