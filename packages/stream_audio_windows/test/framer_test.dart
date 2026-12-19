import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

Framer _new(AudioInput input) => Framer(
  AudioStreamConfig(
    input: input,
    buffers: AudioBufferLimits(maxWriteBytes: 8192, inputCapacityBytes: 8192),
  ),
);
Matcher _error(String code) =>
    throwsA(isA<AudioException>().having((e) => e.code, 'code', code));

void main() {
  test('Opus enforces its own capacity and packet limits before admission', () {
    final input = OpusPacketInput(channels: 2);
    expect(() => _new(input), _error('invalidInput'));
    final f = Framer(
      AudioStreamConfig(
        input: input,
        buffers: AudioBufferLimits(
          maxWriteBytes: 131072,
          inputCapacityBytes: 131072,
        ),
      ),
    );
    expect(
      () => f.accept([Uint8List(1), Uint8List(65537)]),
      _error('inputTooLarge'),
    );
    expect(f.next(eof: false), isNull);
    final packet = Uint8List(65536)
      ..[0] = 255
      ..[1] = 241;
    expect(f.accept([packet]), isTrue);
    expect(f.next(eof: true), packet);
  });
  test('ID3 larger than capacity, VBR and padding survive byte splits', () {
    final f = _new(const Mp3Input());
    final first = [0xff, 0xf3, 0x84, 0xc4, ...List.filled(188, 1)];
    final second = [0xff, 0xf3, 0x96, 0xc4, ...List.filled(237, 2)];
    final frames = <List<int>>[];
    for (final byte in [
      73,
      68,
      51,
      3,
      0,
      0,
      0,
      0,
      65,
      0,
      ...List.filled(8320, 0),
      ...first,
      ...second,
      84,
      65,
      71,
      ...List.filled(125, 0),
    ]) {
      expect(f.accept(Uint8List.fromList([byte])), isTrue);
      final frame = f.next(eof: false);
      if (frame != null) frames.add(frame.toList());
    }
    expect(f.next(eof: true), isNull);
    expect(frames, [first, second]);
  });
  test('ADTS strips CRC, builds ASC and rejects midstream rate changes', () {
    final f = _new(const AdtsInput());
    f.accept(
      Uint8List.fromList([255, 240, 0x58, 0x40, 1, 0x7f, 0xfc, 0, 0, 10, 20]),
    );
    expect(f.next(eof: false), [10, 20]);
    expect(f.format?.asc, 0x1308);
    f.accept(Uint8List.fromList([255, 241, 0x4c, 0x40, 1, 0x1f, 0xfc, 0]));
    expect(() => f.next(eof: false), _error('unsupportedFormat'));
  });
  test(
    'invalid sync, partial headers, and free-format are distinct failures',
    () {
      for (final (bytes, error) in [
        ([73, 68, 51, 4, 0, 0, 0, 0, 0, 0], 'malformedInput'),
        ([0, 0, 0, 0], 'malformedInput'),
        ([255, 243, 4, 0], 'unsupportedFormat'),
        ([255, 243, 132], 'truncatedInput'),
        ([73, 68, 51, 4, 0, 0, 0, 0, 0, 1], 'truncatedInput'),
      ]) {
        final f = _new(const Mp3Input())..accept(Uint8List.fromList(bytes));
        expect(() => f.next(eof: true), _error(error));
      }
    },
  );
  test('high AAC-LC rates share the same ASC for ADTS and raw packets', () {
    for (final (index, rate) in [(0, 96000), (1, 88200), (2, 64000)]) {
      final adts = _new(const AdtsInput());
      adts.accept(
        Uint8List.fromList([255, 241, 0x40 | index << 2, 0x80, 1, 31, 252, 10]),
      );
      expect(adts.next(eof: true), [10]);
      final asc = 0x1010 | index << 7;
      final raw = _new(
        AacPacketInput(
          audioSpecificConfig: Uint8List.fromList([asc >> 8, asc & 255]),
        ),
      );
      expect(adts.format, raw.format);
      expect(raw.format?.rate, rate);
    }
  });
  test('AAC packet validation precedes partial admission', () {
    for (final asc in [
      [0x2b, 8],
      [0x13, 12],
      [0x13, 8, 0],
      [0x17, 0x88],
    ]) {
      expect(
        () =>
            _new(AacPacketInput(audioSpecificConfig: Uint8List.fromList(asc))),
        _error('unsupportedFormat'),
      );
    }
    final f = _new(
      AacPacketInput(audioSpecificConfig: Uint8List.fromList([0x13, 8])),
    );
    expect(
      () => f.accept([
        Uint8List(1),
        Uint8List.fromList([255, 241, 0]),
      ]),
      _error('invalidInput'),
    );
    expect(f.next(eof: false), isNull);
    final batch = [
      Uint8List.fromList([1, 2]),
      Uint8List.fromList([3, 4]),
    ];
    f.accept([Uint8List(8190)]);
    expect(f.accept(batch), isFalse);
    expect(f.next(eof: false)!.length, 8190);
    expect(f.accept(batch), isTrue);
    expect(f.next(eof: false), [1, 2]);
    expect(f.next(eof: true), [3, 4]);
    expect(f.next(eof: true), isNull);
  });
}
