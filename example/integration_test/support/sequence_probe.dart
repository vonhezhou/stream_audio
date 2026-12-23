import 'dart:async';
import 'dart:typed_data';

import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

// 记录真实平台的物理输出操作，避免串行回退也通过时长断言。
class SequenceProbe extends StreamAudioPlatform {
  SequenceProbe(this.backend, {this.keepHistory = true});
  final bool keepHistory;
  final StreamAudioPlatform backend;
  late ObservedOutput output;
  @override
  Future<AudioConnection> create() async =>
      output = ObservedOutput(await backend.create(), keepHistory);
}

class ObservedOutput extends AudioConnection
    implements SequenceDecoderFactory, PcmBoundaryCapacity {
  @override
  int get maxPendingPcmBoundaries => switch (device) {
    PcmBoundaryCapacity capacity => capacity.maxPendingPcmBoundaries,
    _ => 2,
  };

  ObservedOutput(this.device, this.keepHistory);
  final bool keepHistory;
  int openCount = 0;
  int markCount = 0;
  final AudioConnection device;
  SequenceDecoderFactory get factory => device as SequenceDecoderFactory;
  final opened = <int>[];
  final formats = <(int, int)>[];
  final marked = <int>[];
  final secondMark = Completer<void>();
  Future<void>? holdFirstMark;
  Future<void>? Function(int number)? beforeMarkAck;
  void Function()? onMarkStart;
  void Function(int)? onMark;
  Future<void> Function(int)? afterOpen;
  Future<void> Function(int)? afterResume;
  Future<void> Function(int, Uint8List)? afterWrite;
  final successorSubmitted = Completer<void>();
  int decoderCount = 0;

  // 仅供首段排队对照。先打开空连接，名额放行后才接收输入和解码回调。
  Future<SequenceDecoder> Function(DecodedBlock)? preparedConnection;

  void Function()? onDecoderRequest;
  void Function(int)? onFirstBlock;
  void Function(int)? onSuccessorWrite;
  // 仅在诊断压测中观测解码块抵达 Dart 和共享输出确认的时间。
  void Function(int decoder, int bytes, int beginUs, int endUs)? onBlockAck;
  void Function(int decoder, int timeUs)? onFirstSubmit;
  int lastBlockUs = 0, lastAckUs = 0;
  int pendingBlocks = 0;
  @override
  bool get supportsDecoding => factory.supportsDecoding;
  @override
  Future<SequenceDecoder> createDecoder(DecodedBlock receive) {
    const timing = bool.fromEnvironment('SEQUENCE_TIMING');
    onDecoderRequest?.call();
    final index = ++decoderCount;
    final successor = index == 2;
    var first = true;
    final trace = onBlockAck;
    final submit = onFirstSubmit;
    if (!timing && !successor && trace == null && submit == null) {
      return factory.createDecoder(receive);
    }
    final create = preparedConnection ?? factory.createDecoder;
    final decoder = create((format, count) async {
      final begin = timing || trace != null
          ? DateTime.now().microsecondsSinceEpoch
          : 0;
      if (timing) {
        lastBlockUs = begin;
        pendingBlocks++;
      }
      try {
        if (timing && first) {
          first = false;
          onFirstBlock?.call(index);
        }
        final submitted = receive(format, count);
        if (successor) onSuccessorWrite?.call(count);
        await submitted;
        if (timing || trace != null) {
          final end = DateTime.now().microsecondsSinceEpoch;
          if (timing) lastAckUs = end;
          trace?.call(index, count, begin, end);
        }
        if (successor && !successorSubmitted.isCompleted) {
          successorSubmitted.complete();
        }
      } finally {
        if (timing) pendingBlocks--;
      }
    });
    if (submit == null) return decoder;
    return decoder.then(
      (d) => _TimedDecoder(d, index, submit, preparedConnection != null),
    );
  }

  @override
  Future<bool> markPcm(int generation) async {
    onMarkStart?.call();
    final accepted = await factory.markPcm(generation);
    if (accepted) {
      markCount++;
      final pending = beforeMarkAck?.call(markCount);
      if (pending != null) await pending;
      if (keepHistory) marked.add(generation);
      onMark?.call(generation);
    }
    if (markCount == 1 && holdFirstMark != null) await holdFirstMark;
    if (markCount == 2 && !secondMark.isCompleted) secondMark.complete();
    return accepted;
  }

  Future<int> Function(int cursor)? holdCursor;
  @override
  Future<int> freezePcm(int generation) {
    final hold = holdCursor;
    final cursor = factory.freezePcm(generation);
    return hold == null ? cursor : cursor.then(hold);
  }

  @override
  Stream<AudioPlatformEvent> get events => device.events;
  @override
  Future<void> open(int g, AudioStreamConfig config) {
    openCount++;
    if (keepHistory) {
      opened.add(g);
      if (config.input case final PcmInput pcm) {
        formats.add((pcm.sampleRate, pcm.channels));
      }
    }
    final hook = afterOpen;
    final opening = device.open(g, config);
    return hook == null ? opening : opening.then((_) => hook(g));
  }

  @override
  Future<void> write(int g, Uint8List bytes) {
    final hook = afterWrite;
    final sent = device.write(g, bytes);
    return hook == null ? sent : sent.then((_) => hook(g, bytes));
  }

  @override
  Future<void> writePackets(int g, List<Uint8List> packets) =>
      device.writePackets(g, packets);
  void Function()? onEndInput;
  Future<void> Function(int)? beforeEndInput;
  @override
  Future<void> endInput(int g) {
    onEndInput?.call();
    final hook = beforeEndInput;
    return hook == null
        ? device.endInput(g)
        : hook(g).then((_) => device.endInput(g));
  }

  @override
  Future<void> pause(int g) => device.pause(g);
  @override
  Future<void> resume(int g) async {
    await device.resume(g);
    final hook = afterResume;
    if (hook != null) await hook(g);
  }

  Future<void>? holdStop;
  @override
  Future<void> stop(int g) {
    final hold = holdStop;
    return hold == null ? device.stop(g) : hold.then((_) => device.stop(g));
  }

  @override
  Future<void> dispose() => device.dispose();
}

// 只包裹计时用例的解码连接。提交点与解码块到达、写入回执分开记录。
final class _TimedDecoder extends AudioConnection implements SequenceDecoder {
  _TimedDecoder(this.device, this.index, this.record, this.prepared);
  final bool prepared;
  final SequenceDecoder device;
  final int index;
  final void Function(int, int) record;

  @override
  Future<void> submit(int generation, int offset, int length) {
    if (offset == 0) record(index, DateTime.now().microsecondsSinceEpoch);
    return device.submit(generation, offset, length);
  }

  @override
  bool get copiesInputSynchronously => device.copiesInputSynchronously;
  @override
  Stream<AudioPlatformEvent> get events => device.events;
  @override
  Future<void> open(int g, AudioStreamConfig config) {
    if (!prepared) return device.open(g, config);
    if (g != 1 || config.input is! OggOpusInput || config.startPaused) {
      throw StateError('Prepared decoder configuration mismatch');
    }
    return Future.value();
  }

  @override
  Future<void> write(int g, Uint8List data) => device.write(g, data);
  @override
  Future<void> writePackets(int g, List<Uint8List> packets) =>
      device.writePackets(g, packets);
  @override
  Future<void> pause(int g) => device.pause(g);
  @override
  Future<void> resume(int g) => device.resume(g);
  @override
  Future<void> endInput(int g) => device.endInput(g);
  @override
  Future<void> stop(int g) => device.stop(g);
  @override
  Future<void> dispose() => device.dispose();
}
