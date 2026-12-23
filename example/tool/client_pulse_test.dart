import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../../packages/stream_audio_linux/tool/client_host.dart';
import '../integration_test/support/sequence_probe.dart';

// 只在真实重开成功后、序列收到回执前撤销首段，避免依赖定时器碰撞。
final class _StopOnReopen extends SequenceProbe {
  _StopOnReopen(super.backend, this.stopFirst);
  final Future<void> Function() stopFirst;

  @override
  Future<AudioConnection> create() async =>
      output = _RecoveryOutput(await backend.create(), stopFirst);
}

final class _RecoveryOutput extends ObservedOutput
    implements PcmResumeConnection {
  _RecoveryOutput(AudioConnection device, this.stopFirst)
    : super(device, false);
  final Future<void> Function() stopFirst;
  bool first = true;

  @override
  Future<void> openResumed(
    int generation,
    AudioStreamConfig config,
    int previousGeneration,
    int frozenFrames, {
    bool continueItem = true,
  }) async {
    await (device as PcmResumeConnection).openResumed(
      generation,
      config,
      previousGeneration,
      frozenFrames,
      continueItem: continueItem,
    );
    if (first) {
      first = false;
      await stopFirst();
    }
  }
}

void main() {
  final env = Platform.environment;
  if (env['PULSE_SINK'] != 'converted' ||
      env['PULSE_SERVER'] != 'unix:${env['PULSE_RUNTIME_PATH']}/native') {
    throw StateError('Expected private server');
  }
  test('live client sequence', () async {
    final data = File(env['CLIENT_PCM']!).readAsBytesSync();
    final sizes = env['CLIENT_SIZES']!.split(',').map(int.parse).toList();
    final freeze = env['CLIENT_FREEZE'] != 'none';
    final twice = env['CLIENT_FREEZE'] == 'twice';
    final mode = env['CLIENT_FREEZE']!;
    final edge = mode == 'edge';
    final native = env['CLIENT_NATIVE'] == '1';
    final route = mode.startsWith('route');
    final removeHead = mode == 'head' || mode == 'routeHead';
    final limits = AudioBufferLimits(
      decodedCapacity: Duration(milliseconds: int.parse(env['CLIENT_MS']!)),
      startupWatermark: Duration.zero,
      resumeWatermark: Duration.zero,
    );
    final events = ReceivePort();
    final trace = <Object>[];
    int files = 0;
    events.listen((event) {
      if (event is Uint8List) {
        File("${env['CLIENT_TRACE']}.${files++}").writeAsBytesSync(event);
      } else {
        trace.add(event as Object);
      }
    });
    final original = StreamAudioPlatform.instance;
    final streams = <SequenceStream>[];
    final removed = <SequenceStream>{};
    final retry = mode == 'routeReopen';
    final host = ClientHost(
      const String.fromEnvironment('CLIENT_DIR'),
      limits,
      events.sendPort,
      switchOnOpen: retry
          ? 3
          : route
          ? 2
          : null,
      native: native,
    );
    StreamAudioPlatform.instance = retry
        ? _StopOnReopen(host, () async {
            removed.add(streams.first);
            await streams.first.stop();
          })
        : host;
    addTearDown(() {
      events.close();
      StreamAudioPlatform.instance = original;
    });
    final sequence = await AudioSequence.create(
      buffers: limits,
      prefetchThirdPcm: true,
    );
    addTearDown(sequence.dispose);
    final input = PcmInput(sampleRate: native ? 44100 : 48000, channels: 2);
    if (edge) await sequence.pause();
    int start = 0;
    for (final frames in sizes) {
      final item = await sequence.openStream(input);
      streams.add(item);
      final end = start + 4 * frames;
      while (start < end) {
        final next = (start + limits.maxWriteBytes).clamp(start, end);
        await item.write(Uint8List.sublistView(data, start, next));
        start = next;
      }
      if (!edge || streams.length == 1) await item.endInput();
    }
    expect(start, data.length);
    final withdrawals = twice
        ? 2
        : freeze
        ? 1
        : 0;
    for (var i = 0; i < withdrawals; i++) {
      if (edge) {
        // 恢复后立即申请撤销。输出线程在末次提交后停顿，期间设备读完前缀。
        await sequence.resume();
      } else {
        await Future<void>.delayed(
          Duration(milliseconds: int.parse(env['CLIENT_FREEZE_MS']!)),
        );
        await sequence.pause();
      }
      final item = removeHead ? streams.first : streams[streams.length - 1 - i];
      removed.add(item);
      await item.stop();
      if (!edge) await sequence.resume();
    }
    for (final item in streams) {
      final result = await item.done;
      if (route && !removed.contains(item)) {
        trace.add({'outcome': result.outcome.name, 'code': result.error?.code});
        continue;
      }
      expect(
        result.outcome,
        removed.contains(item) ? AudioOutcome.stopped : AudioOutcome.completed,
        reason: result.error.toString(),
      );
    }
    if (route) {
      final fresh = await sequence.openStream(input);
      await fresh.write(Uint8List.sublistView(data, 0, 4096));
      await fresh.endInput();
      expect((await fresh.done).outcome, AudioOutcome.completed);
    }
    await sequence.dispose();
    File(env['CLIENT_TRACE']!).writeAsStringSync(jsonEncode(trace));
  });
}
