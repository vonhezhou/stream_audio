import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:stream_audio_platform_interface/audio_models.dart';

typedef Format = ({int rate, int channels, int asc, int bitrate});

const _rates = [
  96000,
  88200,
  64000,
  48000,
  44100,
  32000,
  24000,
  22050,
  16000,
  12000,
  11025,
  8000,
];
const _unsupported = AudioException(
  'unsupportedFormat',
  'Unsupported compressed audio configuration',
);
const _invalid = AudioException('invalidInput', 'Invalid compressed input');
const _large = AudioException(
  'inputTooLarge',
  'Compressed batch exceeds limits',
);
const _malformed = AudioException('malformedInput', 'Invalid compressed frame');

Format _aac(int asc) {
  final index = (asc >> 7) & 15;
  final channels = (asc >> 3) & 15;
  if (asc >> 11 != 2 ||
      index >= _rates.length ||
      (asc & 7) != 0 ||
      channels < 1 ||
      channels > 2) {
    throw _unsupported;
  }
  return (rate: _rates[index], channels: channels, asc: asc, bitrate: 0);
}

/// 固定容量，帧跨批次时允许部分接管下一批，整批收完才应答。
final class Framer {
  Framer(AudioStreamConfig config)
    : input = config.input,
      limits = config.buffers {
    if (limits.inputCapacityBytes < _packetLimit) throw _invalid;
    if (input case AacPacketInput(:final audioSpecificConfig)) {
      if (audioSpecificConfig.length != 2) throw _unsupported;
      format = _aac(audioSpecificConfig[0] << 8 | audioSpecificConfig[1]);
    } else if (input case OpusPacketInput(:final channels)) {
      format = (rate: 48000, channels: channels, asc: 0, bitrate: 0);
    } else if (input is! Mp3Input && input is! AdtsInput) {
      throw _unsupported;
    }
    _bytes = Uint8List(limits.inputCapacityBytes);
  }
  final AudioInput input;
  final AudioBufferLimits limits;
  late final Uint8List _bytes;
  final _packets = Queue<int>();
  int _start = 0, _end = 0, _cursor = 0, _skip = 0;
  bool _trailer = false, _hasId3 = false;
  Format? format;
  int get _packetLimit => input is OpusPacketInput ? 65536 : 8192;
  int get length => _end - _start;

  bool accept(Object batch) {
    if (input is PacketAudioInput) {
      if (batch is! List<Uint8List>) throw _invalid;
      if (_cursor == 0) {
        if (batch.length > limits.maxPacketsPerWrite) throw _large;
        var sum = 0;
        for (final p in batch) {
          sum += p.length;
          if (p.length > _packetLimit || sum > limits.maxWriteBytes) {
            throw _large;
          }
          if (p.isEmpty ||
              (input is AacPacketInput &&
                  p.length >= 2 &&
                  p[0] == 255 &&
                  p[1] & 0xf6 == 0xf0)) {
            throw _invalid;
          }
        }
      }
      while (_cursor < batch.length) {
        final p = batch[_cursor];
        if (_packets.length >= 1024 || length + p.length > _bytes.length) {
          return false;
        }
        _append(p, 0, p.length);
        _packets.add(p.length);
        _cursor++;
      }
    } else {
      if (batch is! Uint8List) throw _invalid;
      if (batch.length > limits.maxWriteBytes) throw _large;
      final count = min(batch.length - _cursor, _bytes.length - length);
      _append(batch, _cursor, count);
      _cursor += count;
      if (_cursor < batch.length) return false;
    }
    _cursor = 0;
    return true;
  }

  void _append(Uint8List src, int offset, int count) {
    if (_end + count > _bytes.length) {
      _bytes.setRange(0, length, _bytes, _start);
      _end = length;
      _start = 0;
    }
    _bytes.setRange(_end, _end + count, src, offset);
    _end += count;
  }

  int _at(int i) => _bytes[_start + i];
  Uint8List _take(int count, [int header = 0]) {
    final view = Uint8List.sublistView(_bytes, _start + header, _start + count);
    _start += count;
    return view;
  }

  void _set(Format next) {
    final old = format;
    if (old != null &&
        (old.rate != next.rate || old.channels != next.channels)) {
      throw _unsupported;
    }
    format ??= next;
  }

  /// 视图仅在下一次写入前有效，调用方同步送入解码器。
  Uint8List? next({required bool eof}) {
    if (input is PacketAudioInput) {
      return _packets.isEmpty ? null : _take(_packets.removeFirst());
    }
    while (length > 0) {
      if (_skip > 0) {
        final n = min(_skip, length);
        _skip -= n;
        _start += n;
        continue;
      }
      if (_trailer) throw _malformed;
      if (length < 3) break;
      if (input is Mp3Input) {
        if (format == null && _at(0) == 73 && _at(1) == 68 && _at(2) == 51) {
          if (length < 10) break;
          if (_at(3) < 2 || _at(3) > 4) throw _unsupported;
          var size = 0;
          for (var i = 6; i < 10; i++) {
            if (_at(i) > 127) throw _malformed;
            size = (size << 7) | _at(i);
          }
          if (size > 16 * 1024 * 1024) throw _large;
          _hasId3 = true;
          _skip = 10 + size + (_at(3) == 4 && _at(5) & 16 != 0 ? 10 : 0);
          continue;
        }
        if (format != null && _at(0) == 84 && _at(1) == 65 && _at(2) == 71) {
          _skip = 128;
          _trailer = true;
          continue;
        }
        if (length < 4) break;
        if (_at(0) != 255 || _at(1) & 0xe0 != 0xe0) throw _malformed;
        final version = (_at(1) >> 3) & 3;
        final index = _at(2) >> 4;
        final frequency = (_at(2) >> 2) & 3;
        if (version == 1 || index == 15 || frequency == 3) throw _malformed;
        if (version == 0 || _at(1) & 6 != 2 || index == 0) throw _unsupported;
        const high = [
          0,
          32,
          40,
          48,
          56,
          64,
          80,
          96,
          112,
          128,
          160,
          192,
          224,
          256,
          320,
        ];
        const low = [
          0,
          8,
          16,
          24,
          32,
          40,
          48,
          56,
          64,
          80,
          96,
          112,
          128,
          144,
          160,
        ];
        final mpeg1 = version == 3;
        final bitrate = (mpeg1 ? high : low)[index] * 1000;
        final rate = const [44100, 48000, 32000][frequency] ~/ (mpeg1 ? 1 : 2);
        final size = (mpeg1 ? 144 : 72) * bitrate ~/ rate + ((_at(2) >> 1) & 1);
        if (length < size) break;
        _set((
          rate: rate,
          channels: _at(3) >> 6 == 3 ? 1 : 2,
          asc: 0,
          bitrate: bitrate,
        ));
        return _take(size);
      }
      if (_at(0) != 255 || _at(1) & 0xf6 != 0xf0) throw _malformed;
      if (length < 7) break;
      if (_at(2) >> 6 != 1 || _at(6) & 3 != 0) throw _unsupported;
      final header = _at(1) & 1 == 1 ? 7 : 9;
      final size = (_at(3) & 3) << 11 | _at(4) << 3 | _at(5) >> 5;
      if (size <= header) throw _malformed;
      if (length < size) break;
      final channels = (_at(2) & 1) << 2 | _at(3) >> 6;
      _set(_aac(0x1000 | ((_at(2) >> 2) & 15) << 7 | channels << 3));
      return _take(size, header);
    }
    if (eof && (length != 0 || _skip != 0)) {
      throw const AudioException(
        'truncatedInput',
        'Incomplete compressed frame',
      );
    }
    // 纯标签文件没有可播帧，不能与空输入共用成功终态。
    if (eof && _hasId3 && format == null) throw _malformed;
    return null;
  }
}
