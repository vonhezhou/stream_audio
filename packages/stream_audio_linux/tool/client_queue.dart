// 仅用于重采样接入验证。未产出和未获设备回执的源帧都占用预算。
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:stream_audio_linux/src/resampler.dart';
export 'package:stream_audio_linux/src/resampler.dart'
    show
        Conversion,
        PhaseHistory,
        ResampledOutput,
        ResamplerBindings,
        openResampled;
import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

late final DynamicLibrary lib;

final _bindings = ResamplerBindings(lib);
PcmOutput openOutput(
  PcmInput source,
  AudioBufferLimits limits,
  PcmOutput Function(PcmInput) openDevice,
) => openResampled(
  source,
  limits,
  openDevice,
  (sink, capacity, conversion) => Converter(
    aligned: true,
    device: sink,
    capacity: capacity,
    channels: source.channels,
    conversion: conversion,
  ),
);

final class _Immediate implements PcmOutput {
  int pending = 0;
  @override
  int collect() {
    final amount = pending;
    pending = 0;
    return amount;
  }

  @override
  void submit(Uint8List bytes) => pending += bytes.length;
  @override
  void pause(bool value) {}
  @override
  void close() {}
}

final class Converter extends ResampledOutput {
  final void Function(Uint8List)? capture;
  void Function()? onClose;
  void Function()? afterSubmit;
  void Function(Uint8List bytes)? onSubmit;
  void Function(int remaining, int tail)? onFinish;
  void Function(int source, int target)? onFreeze;
  void Function(int source, int target)? onRestore;
  final audio = BytesBuilder();
  Converter({
    required super.aligned,
    super.channels,
    super.conversion,
    this.capture,
    PcmOutput? device,
    int? capacity,
  }) : _start =
           conversion == Conversion.from48 &&
               channels == 2 &&
               capacity != null &&
               capacity < conversion.minimum
           ? BytesBuilder()
           : null,
       super(_bindings, device ?? _Immediate(), historyCapacity: capacity);
  // 仅用于 48 kHz 双声道实验。镜像可能包含将被撤销的样本，恢复时只允许
  // 继承真实前缀。若不足 19 帧，等新数据补齐后重新构造滤波器左侧。
  BytesBuilder? _start;
  (Uint8List, int)? _retained;
  int _realBase = 0;
  int _frozenSource = 0;

  @override
  bool get needsInput => (_start?.isNotEmpty ?? false) || super.needsInput;
  @override
  bool get hasPendingTail =>
      (_start?.isNotEmpty ?? false) || super.hasPendingTail;

  void _prime(Uint8List data) {
    final prefix = Uint8List(160 * 4 + _realBase * 4);
    for (var i = 1; i <= 18; i++) {
      prefix.setRange((160 - i) * 4, (161 - i) * 4, data, i * 4);
    }
    prefix.setRange(160 * 4, prefix.length, data);
    super.restore((prefix, 147 + (_retained?.$2 ?? 0)));
    _retained = null;
    _start = null;
  }

  @override
  void submit(Uint8List bytes) {
    final start = _start;
    if (start == null) return super.submit(bytes);
    final count = bytes.length.clamp(0, 19 * 4 - start.length);
    start.add(Uint8List.sublistView(bytes, 0, count));
    if (start.length < 19 * 4) return;
    final data = start.takeBytes();
    _prime(data);
    super.submit(Uint8List.sublistView(data, _realBase * 4));
    if (bytes.length > count) super.submit(Uint8List.sublistView(bytes, count));
  }

  @override
  void restore((Uint8List, int) state) {
    final start = _start;
    _realBase = state.$1.length ~/ 4;
    if (start == null || _realBase >= 37) {
      _start = null;
      super.restore(state);
    } else {
      _retained = state;
      if (_realBase >= 19) {
        _prime(state.$1);
      } else {
        start.add(state.$1);
      }
    }
    onRestore?.call(_realBase, state.$2);
  }

  @override
  (Uint8List, int)? savePhase() {
    if (_retained != null) return _retained;
    final state = super.savePhase();
    if (state == null || state.$1.length <= (_realBase + _frozenSource) * 4) {
      return state;
    }
    // 历史按整数周期截取，超出真实输入时首个周期必为镜像。
    return (Uint8List.sublistView(state.$1, 160 * 4), state.$2 - 147);
  }

  @override
  void deliver(Uint8List bytes) {
    if (device is _Immediate) audio.add(bytes);
    onSubmit?.call(bytes);
    super.deliver(bytes);
    afterSubmit?.call();
  }

  @override
  void finish() {
    final start = _start;
    _start = null;
    if (start != null) {
      if (_retained case final state?) super.restore(state);
      _retained = null;
      if (start.length > _realBase * 4) {
        super.submit(Uint8List.sublistView(start.takeBytes(), _realBase * 4));
      }
    }
    onFinish?.call(emitted - acknowledged, pendingFrames);
    super.finish();
  }

  @override
  int frozenPrefixBytes(int returnedBytes) {
    final delta = super.frozenPrefixBytes(returnedBytes);
    _frozenSource = (returnedBytes + delta) ~/ sourceFrameBytes;
    onFreeze?.call(_frozenSource, frozenTarget);
    return delta;
  }

  @override
  void close() {
    super.close();
    onClose?.call();
    capture?.call(audio.takeBytes());
  }
}

String trial(
  int capacity,
  Uint8List data,
  Uint8List reference,
  bool direct,
  bool aligned, {
  bool finalSequence = false,
  bool mirror = false,
}) {
  final converter = Converter(
    aligned: aligned,
    capacity: mirror ? capacity : null,
  );
  final input = PcmInput(sampleRate: 48000, channels: 2);
  final config = AudioStreamConfig(
    input: input,
    buffers: AudioBufferLimits(
      maxWriteBytes: 4,
      inputCapacityBytes: 4,
      decodedCapacity: Duration(
        microseconds: (capacity * 1000000 + 47999) ~/ 48000,
      ),
      startupWatermark: Duration.zero,
      resumeWatermark: Duration.zero,
    ),
  );
  int? neededAt;
  final p = Playback(
    1,
    input,
    config,
    converter,
    (event) => neededAt = event.pcmInputNeededAtBytes,
  );
  var offset = 0, marked = false;
  try {
    for (var tick = 0; ; tick++) {
      final previous = (
        offset,
        p.played,
        p.scheduled,
        p.length,
        marked,
        p.eof,
        converter.finished,
      );
      if (offset < data.length &&
          p.accept(
            DecodedWrite(Uint8List.sublistView(data, offset, offset + 4)),
          )) {
        offset += 4;
        if (!direct && offset == 1151 * 4 && offset < data.length) {
          p.markPcm(tick);
        }
      }
      if (!marked && offset == data.length) {
        if (!direct) p.markPcm(tick);
        marked = true;
        if (direct) p.end(tick);
      }
      final done = p.pump(tick);
      if (p.played + p.scheduled + p.length != offset ||
          p.scheduled + p.length > capacity * 4 ||
          p.played != converter.returned * 4) {
        throw StateError('Invalid source accounting');
      }
      if (done) {
        final actual = converter.audio.toBytes();
        if (p.played != data.length || actual.length != reference.length) {
          throw StateError('Frame count mismatch');
        }
        final samples = Int16List.sublistView(actual);
        final expected = Int16List.sublistView(reference);
        var peak = 0;
        for (var i = 0; i < samples.length; i++) {
          final diff = (samples[i] - expected[i]).abs();
          if (diff > peak) peak = diff;
        }
        if (peak > 0) return 'mismatch:$peak';
        return 'ok';
      }
      // 无后继时，序列需要游标先到段末才会发送最终 EOF。
      if (!direct &&
          marked &&
          !p.eof &&
          (p.played == offset || (finalSequence && neededAt == offset))) {
        // 仅模拟所有段已封口、确认不会再追加的情形。
        p.end(tick);
      }
      if (previous ==
          (
            offset,
            p.played,
            p.scheduled,
            p.length,
            marked,
            p.eof,
            converter.finished,
          )) {
        try {
          p.pump(tick + 10001);
          throw StateError('Expected stall');
        } on AudioException catch (e) {
          if (e.code != 'outputStalled') rethrow;
        }
        return '${marked ? "tail" : "pressure"}:${p.played ~/ 4}/${p.scheduled ~/ 4}/${p.length ~/ 4}';
      }
    }
  } finally {
    p.close();
  }
}

Future<Uint8List> referenceAudio(
  String program,
  Uint8List data, {
  int rate = 48000,
}) async {
  final n = data.length ~/ 4;
  final proc = await Process.start(program, [
    rate == 32000 ? '2048' : '4096',
    'flush',
    if (rate != 48000) '$rate',
  ]);
  final ref = proc.stdout.fold(BytesBuilder(), (b, bytes) => b..add(bytes));
  proc.stdin
    ..add(data)
    ..add(Uint8List(256 * 4));
  await proc.stdin.close();
  if (await proc.exitCode != 0) throw StateError('Reference failed');
  return (await ref).toBytes().sublist(0, ((n * 44100 + rate - 1) ~/ rate) * 4);
}

Future<void> main(List<String> args) async {
  lib = DynamicLibrary.open(args[0]);
  final tiny = args.contains('--tiny');
  stdout.writeln('frames,capacity,offset32,direct,sequence,finalSequence');
  for (final n
      in tiny ? [1, 16, 18, 19, 20, 36, 37, 48, 3456] : [1, 16, 37, 48, 3456]) {
    final data = Uint8List.fromList(
      List.generate(n * 4, (i) => (i * 17 + 31) & 255),
    );
    final reference = await referenceAudio(args[1], data);
    for (final aligned in [false, true]) {
      for (final cap
          in tiny
              ? [...List.generate(19, (i) => 19 + i), 40, 64, 96, 1920]
              : [1, 16, 32, 36, 37, 38, 39, 40, 64, 96, 1920]) {
        final a = trial(cap, data, reference, true, aligned, mirror: tiny);
        final b = trial(cap, data, reference, false, aligned, mirror: tiny);
        final c = trial(
          cap,
          data,
          reference,
          false,
          aligned,
          finalSequence: true,
          mirror: tiny,
        );
        stdout.writeln('$n,$cap,${aligned ? 0 : 4},$a,$b,$c');
        // 未通知 EOF 的序列作为负对照，必须稳定停在尾部。
        if (a != 'ok' ||
            (tiny ? !b.startsWith('tail:') : b != 'ok') ||
            c != 'ok') {
          exitCode = 1;
        }
      }
    }
  }
}
