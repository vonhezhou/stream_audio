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
  Compressed(this.generation, this.config, this.create, this.emit)
    : paused = config.startPaused {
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
    for (var i = 0; i < 64; i++) {
      final p = pcm;
      if (p != null && (p.free == 0 || p.eof)) return;
      final data = block;
      if (data != null) {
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
        if (p == null) {
          _open(PcmInput(sampleRate: 48000, channels: source.channels), now);
        } else if (p.input.channels != source.channels) {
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
            if (p!.played + p.length + p.scheduled == 0) {
              throw const AudioException('malformedInput', 'No decoded audio');
            }
            p.end(now);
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
    // PulseAudio 插值时钟会频繁归还少量帧，仅在写入阻塞时提前回收。
    final active = pcm;
    if (active != null &&
        (Platform.isWindows || (Platform.isLinux && _waitingForInputSpace))) {
      return active.pump(now, afterCollect: _fill);
    }
    _fill(now);
    final p = pcm;
    if (p == null) return ogg?.done ?? eof;
    final full = p.free == 0;
    final done = p.pump(now);
    if (full && p.free > 0 && !p.eof) more = true;
    return done;
  }

  @override
  int? delay(int now) {
    if (more) return pcm?.delay(now, refill: true) ?? 1;
    if (pcm?.free != 0 && ogg?.needsPoll == true) return 5;
    return pcm?.delay(now);
  }

  @override
  void notify(AudioState state, [AudioException? error]) {
    if (pcm == null) {
      emit(
        AudioPlatformEvent(generation: generation, state: state, error: error),
      );
    } else {
      pcm!.notify(state, error);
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
