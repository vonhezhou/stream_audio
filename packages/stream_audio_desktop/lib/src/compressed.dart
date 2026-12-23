import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:stream_audio_platform_interface/audio_models.dart';

import 'decoder.dart';
import 'framer.dart';
import 'opus.dart';
import 'playback.dart';
import 'output.dart';

final class Compressed implements Session {
  Compressed(
    this.generation,
    this.config,
    this.create,
    this.emit, {
    this.window,
  }) : paused = config.startPaused {
    window?.begin(generation);
    final input = config.input;
    if (input is OggOpusInput || input is OpusPacketInput) {
      if (!opusAvailable()) {
        throw const AudioException(
          'unsupportedFormat',
          'Opus decoder unavailable',
        );
      }
      if (input is OggOpusInput) {
        ogg = OggDecoder(config.buffers);
      } else {
        framer = Framer(config);
      }
      return;
    }
    framer = Framer(config);
    final mask = codecs();
    if (mask & (config.input is Mp3Input ? 1 : 2) == 0) {
      throw const AudioException(
        'unsupportedFormat',
        'System decoder unavailable',
      );
    }
  }
  @override
  final int generation;
  final AudioStreamConfig config;
  final DecodeWindow? window;
  PcmInput? _format;
  bool _finished = false;
  final PcmOutput Function(PcmInput) create;
  final void Function(AudioPlatformEvent) emit;
  late final Framer framer;
  OggDecoder? ogg;
  Playback? pcm;
  PacketDecoder? decoder;
  Uint8List? block;
  int lastDecode = 0;
  bool paused, eof = false, draining = false, pulling = false, more = false;
  int inputsWithoutOutput = 0;
  bool _waitingForInputSpace = false;

  @override
  bool accept(Object batch) {
    if (eof) throw const AudioException('inputClosed', 'Input closed');
    if (ogg case final source?) return source.accept(batch);
    final accepted = framer.accept(batch);
    _waitingForInputSpace = !accepted;
    return accepted;
  }

  @override
  void end(int now) {
    eof = true;
    lastDecode = now;
    ogg?.end();
    pcm?.beginDrain(now);
  }

  @override
  void pause(bool value, int now) {
    paused = value;
    lastDecode = now;
    pcm?.pause(value, now);
  }

  void _open(PcmInput input, int now) {
    _format = input;
    if (window != null) return;
    final output = create(input);
    try {
      pcm = Playback(generation, input, config, output, emit)
        ..pause(paused, now);
      if (eof) pcm!.beginDrain(now);
    } catch (_) {
      output.close();
      rethrow;
    }
  }

  // 最多一个原生输出块待复制。每轮限制工作量，让 stop 和 pause 有机会插入。
  void _fill(int now) {
    more = false;
    if (window?.waiting == true) return;
    for (var i = 0; i < 64; i++) {
      final p = pcm;
      if (p != null && (p.free == 0 || p.eof)) return;
      final data = block;
      if (data != null) {
        if (window case final target?) {
          target.push(_format!, data, config.buffers);
          block = null;
          return;
        }
        final n = min(data.length, p!.free);
        p.accept(Uint8List.sublistView(data, 0, n));
        block = n == data.length ? null : Uint8List.sublistView(data, n);
      } else if (ogg case final source?) {
        block = source.pull();
        if (block == null) {
          if (source.done) {
            p?.end(now);
          } else if (eof && !paused && now - lastDecode >= 10000) {
            throw const AudioException(
              'decoderStalled',
              'No Ogg output after EOF',
            );
          }
          return;
        }
        lastDecode = now;
        if (_format == null) {
          _open(PcmInput(sampleRate: 48000, channels: source.channels), now);
        } else if (_format!.channels != source.channels) {
          throw const AudioException(
            'unsupportedFormat',
            'Ogg channel count changed',
          );
        }
      } else if (pulling) {
        block = decoder!.pull();
        if (block != null) {
          inputsWithoutOutput = 0;
        } else {
          pulling = false;
          if (draining) {
            if (window != null
                ? window!.produced == 0
                : p!.played + p.length + p.scheduled == 0) {
              throw const AudioException('malformedInput', 'No decoded audio');
            }
            _finished = true;
            p?.end(now);
            return;
          }
        }
      } else {
        final frame = framer.next(eof: eof);
        if (frame == null) {
          if (!eof || decoder == null) return;
          draining = true;
        } else {
          if (decoder == null) {
            final f = framer.format!;
            decoder = config.input is OpusPacketInput
                ? OpusDecoder(f.channels)
                : Decoder(f);
            _open(PcmInput(sampleRate: f.rate, channels: f.channels), now);
          }
          if (++inputsWithoutOutput > 64) {
            throw const AudioException(
              'decoderStalled',
              'Decoder produced no PCM',
            );
          }
        }
        decoder!.push(frame);
        pulling = true;
      }
    }
    more = true;
  }

  @override
  bool pump(int now) {
    // waveOut 按块归还，先回收再解码，避免每归还一块就另起 1 ms 定时器。
    // 小容量下延后一轮就可能排空。常规容量的 PulseAudio 会频繁归还少量帧，
    // 仍只在输入受阻时提前回收，避免增加解码次数。
    final active = pcm;
    if (active != null &&
        (Platform.isWindows ||
            config.buffers.decodedCapacity < const Duration(milliseconds: 20) ||
            (Platform.isLinux && _waitingForInputSpace))) {
      return active.pump(now, afterCollect: _fill);
    }
    _fill(now);
    final p = pcm;
    if (window != null) {
      return !window!.waiting &&
          (ogg?.done ?? (_finished || (decoder == null && eof)));
    }
    if (p == null) return ogg?.done ?? eof;
    final full = p.free == 0;
    final done = p.pump(now);
    if (full && p.free > 0 && !p.eof) more = true;
    return done;
  }

  @override
  int? delay(int now) {
    if (window?.waiting == true) return null;
    if (more) return pcm?.delay(now, refill: true) ?? 1;
    final delay = pcm?.delay(now);
    // Ogg 工作线程的轮询不能推迟输出侧更早的补写。
    if (pcm?.free != 0 && ogg?.needsPoll == true) return min(5, delay ?? 5);
    return delay;
  }

  @override
  void notify(
    AudioState state, [
    AudioException? error,
    bool connectionLost = false,
  ]) {
    if (pcm == null) {
      emit(
        AudioPlatformEvent(
          generation: generation,
          state: state,
          error: error,
          connectionLost: connectionLost,
        ),
      );
    } else {
      pcm!.notify(state, error, connectionLost);
    }
  }

  @override
  void close() {
    try {
      pcm?.close();
    } finally {
      decoder?.close();
      ogg?.close();
    }
  }
}

/// FFI 指针只在下一次 pull 前有效。窗口与 Playback 同属输出 isolate。
final class DecodeWindow {
  DecodeWindow(this.report);
  final void Function(Object) report;
  Uint8List? _ring;
  int produced = 0;
  bool waiting = false;
  late int _generation;

  // 旧窗口要保留到同一请求的撤销重放结束。新一代重新从文件偏移零开始。
  void begin(int generation) {
    _generation = generation;
    _ring = null;
    produced = 0;
    waiting = false;
  }

  void push(PcmInput input, Uint8List data, AudioBufferLimits limits) {
    if (waiting ||
        data.isEmpty ||
        data.length > 65536 ||
        data.length % input.bytesPerFrame != 0) {
      throw const AudioException('protocol', 'Invalid decoder output');
    }
    final capacity = max(
      1,
      limits.decodedCapacity.inMicroseconds * input.sampleRate ~/ 1000000,
    );
    final ring = _ring ??= Uint8List(65536 + capacity * input.bytesPerFrame);
    final start = produced % ring.length;
    final first = min(data.length, ring.length - start);
    ring.setRange(start, start + first, data);
    ring.setRange(0, data.length - first, data, first);
    produced += data.length;
    waiting = true;
    report((_generation, input, data.length));
  }

  Uint8List read(int offset, int length) {
    final ring = _ring;
    if (ring == null ||
        length < 1 ||
        length > 65536 ||
        offset < 0 ||
        offset < produced - ring.length ||
        offset + length > produced) {
      throw const AudioException('invalidInput', 'Invalid decoder window');
    }
    final start = offset % ring.length;
    final first = min(length, ring.length - start);
    final result = Uint8List(length);
    result.setRange(0, first, ring, start);
    result.setRange(first, length, ring);
    return result;
  }
}
