import 'dart:async';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'sequence_probe.dart';

// 仅记录测试夹具成功提交的字节。设备消费进度、暂停和关闭均由原输出负责。
class RecordingOutput implements PcmOutput, PcmFreezeCursor {
  RecordingOutput(this.device, this.report);
  final PcmOutput device;
  final SendPort report;
  final data = BytesBuilder();
  int collected = 0;
  int? atFreeze;
  int prefix = 0;

  @override
  int frozenPrefixBytes(int returnedBytes) {
    atFreeze = collected;
    prefix = switch (device) {
      PcmFreezeCursor cursor => cursor.frozenPrefixBytes(returnedBytes),
      _ => 0,
    };
    return prefix;
  }

  @override
  void submit(Uint8List bytes) {
    device.submit(bytes);
    data.add(bytes);
  }

  @override
  int collect() {
    final bytes = device.collect();
    collected += bytes;
    return bytes;
  }

  @override
  void pause(bool paused) => device.pause(paused);
  @override
  void close() {
    device.close();
    report.send((data.takeBytes(), atFreeze ?? collected, prefix));
  }
}

typedef WaveFile = (ByteAudioInput, String);
const _mp3 = (Mp3Input(), 'tone.mp3');
const _adts = (AdtsInput(), 'tone.aac');
const _ogg = (OggOpusInput(), 'opus_mono.ogg');
const desktopPairs = <(WaveFile, WaveFile)>[
  (_mp3, _mp3),
  (_adts, _adts),
  (_ogg, _ogg),
  (_mp3, _adts),
  (
    (OggOpusInput(), 'opus_independent_first.ogg'),
    (OggOpusInput(), 'opus_independent_second.ogg'),
  ),
];

class DesktopWave {
  DesktopWave(StreamAudioPlatform Function(SendPort) backend) {
    final original = StreamAudioPlatform.instance;
    final port = ReceivePort();
    _outputs = StreamIterator(port.cast<(Uint8List, int, int)>());
    report = port.sendPort;
    StreamAudioPlatform.instance = backend(report);
    addTearDown(() async {
      StreamAudioPlatform.instance = original;
      await _outputs.cancel();
      port.close();
    });
  }
  late final SendPort report;
  late final StreamIterator<(Uint8List, int, int)> _outputs;

  Future<Uint8List> capture() async => (await captureOutput()).$1;

  Future<(Uint8List, int, int)> captureOutput() async {
    expect(
      await _outputs.moveNext().timeout(const Duration(seconds: 3)),
      isTrue,
    );
    return _outputs.current;
  }

  Future<Uint8List> baseline(ByteAudioInput input, Uint8List data) async {
    final player = await StreamAudioPlayer.create();
    try {
      final stream = await player.start(AudioStreamConfig(input: input));
      await stream.write(data);
      await stream.endInput();
      await _completed(stream.done);
      final pcm = await capture();
      expect(pcm.length, greaterThan(12000));
      return pcm;
    } finally {
      await player.dispose();
    }
  }

  Future<void> _completed(Future<AudioResult> done) async {
    final result = await done.timeout(const Duration(seconds: 6));
    expect(
      result.outcome,
      AudioOutcome.completed,
      reason: result.error.toString(),
    );
  }

  Future<void> compare(
    WaveFile a,
    WaveFile b,
    Future<Uint8List> Function(String) load,
  ) async {
    final first = await load(a.$2);
    final second = await load(b.$2);
    final expected = BytesBuilder()
      ..add(await baseline(a.$1, first))
      ..add(await baseline(b.$1, second));
    await _compare(a.$1, first, b.$1, second, expected.takeBytes());
  }

  // 旧输出已经提交后继的一部分。只拼入冻结位置之前的前缀，避免把尚未消费的
  // 队列误当成真实播放，也不以节流后的 snapshot 推测撤销位置。
  Future<void> compareWithdrawal(
    Future<Uint8List> Function(String) load,
  ) async {
    const input = OggOpusInput();
    final first = await load('opus_independent_second.ogg');
    final second = await load('opus_mono.ogg');
    final reference = await baseline(input, first);
    final probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    // 让保留段的未播放部分横跨 DecodeWindow 的环尾。
    const capacity = Duration(milliseconds: 900);
    const wrap = 65536 + 48000 * 2 * 900 ~/ 1000;
    final sequence = await AudioSequence.create(
      buffers: AudioBufferLimits(decodedCapacity: capacity),
    );
    addTearDown(sequence.dispose);
    final cursors = <int>[];
    probe.output.holdCursor = (frame) async {
      cursors.add(frame);
      return frame;
    };
    final kept = await sequence.openStream(input);
    await kept.write(first);
    await kept.endInput();
    final removed = await sequence.openStream(input);
    await removed.write(second);
    await removed.endInput();
    await probe.output.secondMark.future.timeout(const Duration(seconds: 5));
    await removed.stop();
    expect((await removed.done).outcome, AudioOutcome.stopped);
    await _completed(kept.done);
    expect(probe.output.opened, [1, 2]);
    expect(probe.output.formats, [(48000, 1), (48000, 1)]);
    final (old, returned, prefix) = await captureOutput();
    final consumed = cursors.single * 2;
    final (replayed, drained, _) = await captureOutput();
    expect(old.length, greaterThan(reference.length));
    expect(consumed, greaterThan(0));
    expect(consumed, lessThan(wrap));
    expect(reference.length, greaterThan(wrap));
    // 对照设备实际报告的块内位置，单声道的半帧读数不用于恢复。
    expect(prefix, inInclusiveRange(0, 960 * 2));
    expect(consumed, returned + (prefix.isEven ? prefix : 0));
    expect(drained, replayed.length);
    expect(consumed + drained, reference.length);
    expect(
      Uint8List.sublistView(old, 0, consumed),
      Uint8List.sublistView(reference, 0, consumed),
    );
    expect(replayed, Uint8List.sublistView(reference, consumed));
  }

  Future<void> comparePcm() async {
    final pcm = PcmInput(sampleRate: 48000, channels: 1);
    final rng = Random(11999);
    final data = Uint8List.fromList(
      List.generate(48000, (_) => rng.nextInt(256)),
    );
    // 限制音量，保留非周期输入和未对齐的分块。
    for (var i = 1; i < data.length; i += 2) {
      data[i] = (data[i] >> 4) - 8;
    }
    await _compare(
      pcm,
      Uint8List.sublistView(data, 0, 23998),
      pcm,
      Uint8List.sublistView(data, 23998),
      data,
    );
  }

  Future<void> _compare(
    ByteAudioInput a,
    Uint8List first,
    ByteAudioInput b,
    Uint8List second,
    Uint8List expected,
  ) async {
    final probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    final sequence = await AudioSequence.create();
    addTearDown(sequence.dispose);
    Future<SequenceStream> add(ByteAudioInput input, Uint8List bytes) async {
      final stream = await sequence.openStream(input);
      for (var i = 0; i < bytes.length; i += 381) {
        await stream.write(
          Uint8List.sublistView(bytes, i, min(i + 381, bytes.length)),
        );
      }
      await stream.endInput();
      return stream;
    }

    final streams = [await add(a, first), await add(b, second)];
    for (final stream in streams) {
      await _completed(stream.done);
    }
    expect(probe.output.opened, [1]);
    expect(probe.output.marked, [1, 1]);
    expect(probe.output.decoderCount, a is PcmInput ? 0 : 2);
    final actual = await capture();
    expect(actual.length, expected.length);
    expect(actual, expected);
  }
}
