import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../../packages/stream_audio_linux/tool/client_queue.dart' as conversion;
import '../integration_test/support/sequence_probe.dart';

// 每轮立即归还已提交字节，不保留 PCM。只测资源回收，不测声卡时序。
class _Sink implements PcmOutput {
  _Sink([this.report]);
  final SendPort? report;
  int received = 0;
  int pending = 0;
  @override
  void submit(Uint8List bytes) {
    pending += bytes.length;
    received += bytes.length;
  }

  @override
  int collect() {
    final bytes = pending;
    pending = 0;
    return bytes;
  }

  @override
  void pause(bool paused) {}
  @override
  void close() => report?.send((received, pending));
}

class _Desktop extends DesktopAudio {
  _Desktop(SendPort? report)
    : super('test', (client) {
        if (report == null) return runWorker(client, (_) => _Sink(), null);
        final bindings = conversion.ResamplerBindings(
          DynamicLibrary.open('libstream_audio_linux.so'),
        );
        runConfiguredWorker(client, (source, config) {
          return conversion.openResampled(
            source,
            config.buffers,
            (target) {
              if (target.sampleRate != 44100 || target.channels != 2) {
                throw StateError('Expected stereo 44.1 kHz output');
              }
              return _Sink(report);
            },
            (sink, capacity, ratio) => conversion.ResampledOutput(
              bindings,
              sink,
              channels: source.channels,
              conversion: ratio,
              historyCapacity: capacity,
            ),
          );
        }, null);
      }, () => true);
}

void main() => desktopSoak();

void desktopSoak({bool pulse = false}) {
  const count = int.fromEnvironment('SOAK_BATCHES', defaultValue: 9600);
  const pcm = bool.fromEnvironment('SOAK_PCM');
  const label = pcm
      ? 'desktop PCM sequence control'
      : 'desktop decoder turnover with bounded output';
  test(label, () async {
    if (count < 3 || count % 3 != 0) throw ArgumentError.value(count);
    final files = pcm
        ? <(ByteAudioInput, Uint8List)>[
            (
              PcmInput(sampleRate: 48000, channels: 1),
              Uint8List(48000 * 384 ~/ 1000 * 2),
            ),
          ]
        : await _encodedFiles();
    final original = StreamAudioPlatform.instance;
    const converted = bool.fromEnvironment('SOAK_CONVERTED');
    final report = converted && !pulse ? ReceivePort() : null;
    if (report != null) addTearDown(report.close);
    final probe = SequenceProbe(
      pulse ? original : _Desktop(report?.sendPort),
      keepHistory: false,
    );
    StreamAudioPlatform.instance = probe;
    addTearDown(() => StreamAudioPlatform.instance = original);
    final sequence = await AudioSequence.create();
    addTearDown(sequence.dispose);
    final pending = <SequenceStream>[];
    final clock = Stopwatch()..start();
    // 只在短对照中记录各段事件，长播仍保持固定采样频率。
    void trace(int index, String phase) {
      if (pulse && count <= 12) {
        stdout.writeln(
          'PULSE_STEP index=$index phase=$phase us=${clock.elapsedMicroseconds}',
        );
      }
    }

    var completed = 0;
    Future<void> collect() async {
      final stream = pending.removeAt(0);
      final result = await stream.done.timeout(const Duration(seconds: 5));
      if (result.outcome != AudioOutcome.completed ||
          stream.snapshot?.position != const Duration(milliseconds: 384) ||
          stream.snapshot?.buffered != Duration.zero) {
        throw StateError(
          'Request $completed ${stream.input.runtimeType}: ${result.error} ${stream.snapshot?.position}',
        );
      }
      trace(completed, 'done');
      completed++;
      if (completed % (pulse ? 30 : 240) == 0 || completed == count) {
        stdout.writeln(
          jsonEncode({
            'completed': completed,
            'pid': pid,
            if (pcm) 'pcm': true,
            'elapsedMs': clock.elapsedMilliseconds,
            'rssBytes': ProcessInfo.currentRss,
            'outputs': probe.output.openCount,
            'marks': probe.output.markCount,
            'decoders': probe.output.decoderCount,
          }),
        );
      }
    }

    for (var i = 0; i < count; i++) {
      if (pending.length == 2) await collect();
      final (format, data) = files[i % files.length];
      final stream = await sequence.openStream(format);
      trace(i, 'open');
      pending.add(stream);
      await stream.write(data);
      trace(i, 'write');
      await stream.endInput();
      trace(i, 'seal');
    }
    while (pending.isNotEmpty) {
      await collect();
    }
    expect(sequence.currentStream, isNull);
    expect(probe.output.decoderCount, pcm ? 0 : count);
    expect(probe.output.markCount, count);
    expect(probe.output.openCount, 1);
    if (report != null) {
      await sequence.dispose();
      // 整条序列只在尾部向上取整，逐段舍入会累积误差。
      const frames = (count * 384 * 44100 + 999) ~/ 1000;
      expect(await report.first, (frames * 4, 0));
    }
  }, timeout: Timeout(Duration(seconds: 10 + (pulse ? count : count ~/ 5))));
}

Future<List<(ByteAudioInput, Uint8List)>> _encodedFiles() async {
  const signals = String.fromEnvironment('SOAK_SIGNALS');
  const silent = String.fromEnvironment(
    'SOAK_FIXTURES',
    defaultValue: '../build/validation/m6/sequence-fixtures.json',
  );
  const prefix = signals == '' ? 'SILENT_' : '';
  final fixtures = jsonDecode(
    await File(signals == '' ? silent : signals).readAsString(),
  ) as Map<String, dynamic>;
  return <(ByteAudioInput, Uint8List)>[
    (const Mp3Input(), base64Decode(fixtures['${prefix}MP3'] as String)),
    (const AdtsInput(), base64Decode(fixtures['${prefix}ADTS'] as String)),
    (const OggOpusInput(), base64Decode(fixtures['${prefix}OGG'] as String)),
  ];
}
