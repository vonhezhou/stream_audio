import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_example/ready_bytes.dart';

import 'aac_packets_test.dart' show splitAdts;
import 'support/windows_performance.dart';

const _batches = int.fromEnvironment('PERF_BATCHES', defaultValue: 32);
const _caseFilter = String.fromEnvironment('PERF_CASE');
const _rounds = int.fromEnvironment('PERF_ROUNDS', defaultValue: 2);
const _resources = MethodChannel('dev.streamaudio/example-reliability');

// 仅 Linux 首次预热时读取系统时钟频率，测量窗口内不创建子进程。
final _ticksPerSecond = int.parse(
  (Process.runSync('getconf', ['CLK_TCK']).stdout as String).trim(),
);

Future<Map<String, dynamic>> _readResources() async {
  if (Platform.isWindows) return windowsResources();
  if (Platform.isLinux) {
    final stat = File('/proc/self/stat').readAsStringSync();
    // comm 可包含空格和括号，右括号后从字段 3 开始。14、15 为整个进程的用户和内核时钟。
    final fields = stat.substring(stat.lastIndexOf(')') + 2).split(' ');
    final ticks = int.parse(fields[11]) + int.parse(fields[12]);
    return {'pid': pid, 'processCpuUs': ticks * 1000000 ~/ _ticksPerSecond};
  }
  return (await _resources.invokeMapMethod<String, dynamic>('resources'))!;
}

class _Run {
  _Run(this.kind, this.chunk, this.round, {this.group = 1});
  final String kind;
  final int chunk;
  final int round;
  final int group;
  final ready = Completer<void>();
  final start = Completer<void>();
  final finished = Completer<Map<String, Object?>>();
}

Map<String, int> _distribution(List<int> values) {
  final sorted = values.toList()..sort();
  int percentile(double p) => sorted[(p * sorted.length).ceil() - 1];
  return {
    'count': sorted.length,
    'p50Us': percentile(.50),
    'p95Us': percentile(.95),
    'p99Us': percentile(.99),
    'maxUs': sorted.last,
    'totalUs': sorted.fold(0, (a, b) => a + b),
  };
}

Future<Map<String, Object?>> _measure(
  _Run run,
  Uint8List adts,
  List<Uint8List> packets,
  int batches,
) async {
  // Prepare caller views outside the timed region. Public API ownership copies
  // and the real transport/decoder/output path remain inside it.
  final chunks = <Uint8List>[
    if (run.kind == 'adts')
      for (var i = 0; i < adts.length; i += run.chunk)
        Uint8List.sublistView(adts, i, min(adts.length, i + run.chunk)),
  ];
  final groups = <List<Uint8List>>[
    if (run.kind != 'adts')
      for (var i = 0; i < packets.length; i += run.chunk)
        packets.sublist(i, min(packets.length, i + run.chunk)),
  ];
  final resourcesBefore = await _readResources();
  final rssBefore = ProcessInfo.currentRss;
  final wall = Stopwatch()..start();
  final player = await StreamAudioPlayer.create();
  StreamSubscription<AudioSnapshot>? subscription;
  final latencies = <int>[];
  final firstWriteClock = Stopwatch();
  int? firstPlayingUs;
  var underrunTransitions = 0;
  var maxBufferedUs = 0;
  AudioState? previous;
  late AudioStream stream;
  late int createOpenUs;
  late int eofDrainUs;
  late int playbackWallUs;
  try {
    stream = await player.start(
      AudioStreamConfig(
        input: run.kind == 'adts'
            ? const AdtsInput()
            : AacPacketInput(
                audioSpecificConfig: Uint8List.fromList([0x13, 0x08]),
              ),
        buffers: AudioBufferLimits(
          maxWriteBytes: 8192,
          inputCapacityBytes: 8192,
        ),
      ),
    );
    createOpenUs = wall.elapsedMicroseconds;
    subscription = stream.snapshots.listen((snapshot) {
      maxBufferedUs = max(maxBufferedUs, snapshot.buffered.inMicroseconds);
      if (snapshot.state == AudioState.playing) {
        firstPlayingUs ??= firstWriteClock.elapsedMicroseconds;
      }
      if (firstPlayingUs != null &&
          !snapshot.inputClosed &&
          snapshot.state == AudioState.buffering &&
          previous != AudioState.buffering) {
        underrunTransitions++;
      }
      previous = snapshot.state;
    });
    firstWriteClock.start();
    for (var batch = 0; batch < batches; batch++) {
      if (run.group > 1) {
        // 合并和复制也计入写入耗时，每批结束立即冲出余量。
        final ready = readyByteBatches(
          chunks,
          maxWriteBytes: stream.config.buffers.maxWriteBytes,
          maxFragments: run.group,
        ).iterator;
        while (true) {
          final watch = Stopwatch()..start();
          if (!ready.moveNext()) break;
          await stream
              .write(ready.current)
              .timeout(const Duration(seconds: 10));
          latencies.add(watch.elapsedMicroseconds);
        }
        continue;
      }
      final count = run.kind == 'adts' ? chunks.length : groups.length;
      for (var i = 0; i < count; i++) {
        final watch = Stopwatch()..start();
        if (run.kind == 'adts') {
          await stream.write(chunks[i]).timeout(const Duration(seconds: 10));
        } else {
          await stream
              .writePackets(groups[i])
              .timeout(const Duration(seconds: 10));
        }
        latencies.add(watch.elapsedMicroseconds);
      }
    }
    final eof = Stopwatch()..start();
    await stream.endInput();
    final result = await stream.done.timeout(const Duration(seconds: 15));
    eofDrainUs = eof.elapsedMicroseconds;
    playbackWallUs = wall.elapsedMicroseconds;
    expect(result.outcome, AudioOutcome.completed, reason: '${result.error}');
    expect(
      stream.snapshot.position.inMicroseconds,
      batches * packets.length * 1024 * 1000000 ~/ 24000,
    );
    expect(maxBufferedUs, lessThanOrEqualTo(500000));
    expect(firstPlayingUs, isNotNull);
  } finally {
    await subscription?.cancel();
    await player.dispose().timeout(const Duration(seconds: 5));
  }
  final wallUs = wall.elapsedMicroseconds;
  final resourcesAfter = await _readResources();
  final cpuUs =
      (resourcesAfter['processCpuUs'] as int) -
      (resourcesBefore['processCpuUs'] as int);
  return {
    'kind': run.kind,
    'chunk': run.chunk,
    if (_caseFilter == 'adts:groups') 'group': run.group,
    'round': run.round,
    'batches': batches,
    'audioUs': stream.snapshot.position.inMicroseconds,
    'inputBytes':
        batches *
        (run.kind == 'adts'
            ? adts.length
            : packets.fold<int>(0, (a, b) => a + b.length)),
    'writeCalls': latencies.length,
    'writeLatency': _distribution(latencies),
    'createOpenUs': createOpenUs,
    'firstPlayingEventUs': firstPlayingUs,
    'eofDrainUs': eofDrainUs,
    'playbackWallUs': playbackWallUs,
    'wallIncludingDisposeUs': wallUs,
    'processCpuUs': cpuUs,
    'processCpuPercentOfOneCore': cpuUs / wallUs * 100,
    'bufferingTransitionsAfterPlaying': underrunTransitions,
    'maxBufferedUs': maxBufferedUs,
    'rssBefore': rssBefore,
    'rssAfter': ProcessInfo.currentRss,
    'resourcesBefore': resourcesBefore,
    'resourcesAfter': resourcesAfter,
  };
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final configured = Completer<void>();
  final runs = <_Run>[
    for (var round = 0; round < _rounds; round++)
      // Reverse order on alternating rounds to expose warmup/order effects.
      ...(round.isEven
          ? [
              _Run('adts', 17, round),
              _Run('adts', 8192, round),
              _Run('aacPackets', 1, round),
              _Run('aacPackets', 9, round),
            ]
          : [
              _Run('aacPackets', 9, round),
              _Run('aacPackets', 1, round),
              _Run('adts', 8192, round),
              _Run('adts', 17, round),
            ]),
  ];
  if (_caseFilter == 'adts:groups') {
    runs.clear();
    for (final size in [1, 8, 16, 1, 16, 8, 8, 16, 1]) {
      runs.add(_Run('adts', 17, runs.length, group: size));
    }
  } else if (_caseFilter.isNotEmpty) {
    runs.removeWhere((run) => '${run.kind}:${run.chunk}' != _caseFilter);
  }
  registerExtension('ext.stream_audio.performance', (_, parameters) async {
    switch (parameters['action']) {
      case 'configure':
        if (!configured.isCompleted) configured.complete();
        return ServiceExtensionResponse.result(
          jsonEncode({
            'runs': runs.length,
            'platform': Platform.operatingSystem,
          }),
        );
      case 'run':
        final run = runs[int.parse(parameters['index']!)];
        await run.ready.future;
        if (!run.start.isCompleted) run.start.complete();
        return ServiceExtensionResponse.result(
          jsonEncode(await run.finished.future),
        );
      case 'ready':
        await runs[int.parse(parameters['index']!)].ready.future;
        return ServiceExtensionResponse.result('{}');
      default:
        return ServiceExtensionResponse.error(
          ServiceExtensionResponse.invalidParams,
          'Unknown action',
        );
    }
  });
  testWidgets('public API end-to-end performance baseline', (_) async {
    expect(kProfileMode, isTrue, reason: 'Use flutter drive --profile');
    expect(_batches, greaterThanOrEqualTo(4));
    expect(_rounds, greaterThan(0));
    expect(runs, isNotEmpty, reason: 'Unknown PERF_CASE');
    final report = <Map<String, Object?>>[];
    binding.reportData = {
      'platform': Platform.operatingSystem,
      'osVersion': Platform.operatingSystemVersion,
      'dartVersion': Platform.version,
      'mode': 'profile',
      'cases': report,
    };
    await configured.future.timeout(const Duration(seconds: 60));
    final data = (await rootBundle.load('assets/audio/tone.aac')).buffer
        .asUint8List();
    final packets = splitAdts(data);
    if (Platform.isIOS) {
      await _resources.invokeMethod<void>('preparePerformance');
      addTearDown(() => _resources.invokeMethod<void>('finishPerformance'));
    }
    // Timeline is already off; warm up codec/output before measured cases.
    await _measure(_Run('adts', 8192, -1), data, packets, 4);
    for (final run in runs) {
      run.ready.complete();
      await run.start.future.timeout(const Duration(seconds: 60));
      try {
        final result = await _measure(run, data, packets, _batches);
        report.add(result);
        run.finished.complete(result);
      } catch (error) {
        // Respond to the driver even when the test fails; never leave its RPC hung.
        run.finished.complete({'error': error.toString()});
        rethrow;
      }
    }
  }, timeout: Timeout(Duration(seconds: _rounds * _batches * 2 + 180)));
}
