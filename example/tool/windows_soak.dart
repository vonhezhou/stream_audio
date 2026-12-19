// 单独的 Release 入口，不在示例及插件中加入长期采样开关。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:stream_audio/stream_audio.dart';

import 'android_memory.dart';

const batches = int.fromEnvironment('SOAK_BATCHES', defaultValue: 9600);

// 仅在 Android 短时归因构建中读取本进程线程，避免给正常长播增加采样开销。
Map<String, int> _threadTicks() {
  final ticks = <String, int>{};
  for (final task in Directory('/proc/self/task').listSync()) {
    try {
      final stat = File('${task.path}/stat').readAsStringSync();
      final end = stat.lastIndexOf(')');
      final fields = stat.substring(end + 2).split(' ');
      final name = stat.substring(stat.indexOf('(') + 1, end);
      final total = int.parse(fields[11]) + int.parse(fields[12]);
      if (total > 0) ticks[name] = (ticks[name] ?? 0) + total;
    } on FileSystemException {
      // 线程可能在列举后退出。
    }
  }
  return ticks;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final mobile = Platform.isAndroid || Platform.isIOS;
  const channel = MethodChannel('dev.streamaudio/example-reliability');
  var log = File('playback.jsonl');
  Timer? sampler;
  Future<void> sampling = Future.value();
  final clock = Stopwatch()..start();
  void record(String phase, Map<String, Object?> fields) {
    if (Platform.isMacOS) {
      stdout.writeln(
        jsonEncode({
          'phase': phase,
          'pid': pid,
          'elapsedUs': clock.elapsedMicroseconds,
          ...fields,
        }),
      );
      return;
    }
    log.writeAsStringSync(
      '${jsonEncode({'phase': phase, 'pid': pid, 'elapsedUs': clock.elapsedMicroseconds, ...fields})}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  Future<void> sample() async {
    final stats = (await channel.invokeMapMethod<String, Object?>(
      'resources',
    ))!;
    final row = {
      'pid': pid,
      'elapsedMs': clock.elapsedMilliseconds,
      'rssBytes': ProcessInfo.currentRss,
      'cpuMs': (stats['processCpuUs'] as int) ~/ 1000,
      if (Platform.isAndroid) 'pssBytes': stats['pssBytes'],
      if (Platform.isAndroid && const bool.fromEnvironment('SOAK_MEMORY'))
        'smapsBytes': await readMemoryRollup(),
      if (Platform.isAndroid && const bool.fromEnvironment('SOAK_THREADS'))
        'threadTicks': _threadTicks(),
    };
    File('${log.parent.path}/resources.jsonl').writeAsStringSync(
      '${jsonEncode(row)}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  try {
    if (!kReleaseMode ||
        !(Platform.isWindows ||
            Platform.isMacOS ||
            Platform.isLinux ||
            mobile) ||
        batches < 1) {
      throw StateError('Expected Release and a positive batch count');
    }
    if (mobile) {
      final path = await channel.invokeMethod<String>('preparePerformance');
      final dir = path ?? Directory.systemTemp.path;
      log = File('$dir/playback.jsonl');
      log.writeAsStringSync('');
      File('$dir/resources.jsonl').writeAsStringSync('');
      runApp(const ColoredBox(color: Color(0xff101010)));
      await sample();
      sampler = Timer.periodic(const Duration(seconds: 30), (_) {
        sampling = sampling.then((_) => sample());
      });
    }
    // 真机内置扬声器上使用 9 帧 24 kHz 单声道 AAC-LC 静音，避免小时级持续外放。
    final bytes = !Platform.isWindows
        ? base64Decode(
            '//FYQAF//AAAIAf/8VhAAX/8AAAgB//xWEABf/wAACAH//FYQAF//AAAIAf/8VhAAX/8AAAgB//xWEABf/wAACAH//FYQAF//AAAIAf/8VhAAX/8AAAgB//xWEABf/wAACAH',
          )
        : (await rootBundle.load('assets/audio/tone.aac')).buffer.asUint8List();
    if (Platform.isWindows && bytes.length != 2882) {
      throw StateError('Unexpected AAC fixture');
    }
    record('start', {
      'batches': batches,
      'bytesPerBatch': bytes.length,
      'platform': Platform.operatingSystem,
      'os': Platform.operatingSystemVersion,
      'dart': Platform.version,
    });
    final player = await StreamAudioPlayer.create();
    StreamSubscription<AudioSnapshot>? sub;
    try {
      final stream = await player.start(
        AudioStreamConfig(
          input: const AdtsInput(),
          buffers: AudioBufferLimits(
            maxWriteBytes: 8192,
            inputCapacityBytes: 8192,
          ),
        ),
      );
      var maxBuffered = 0, gaps = 0, position = 0, writes = 0;
      var playing = false, backwards = false;
      AudioState? previous;
      sub = stream.snapshots.listen((s) {
        maxBuffered = max(maxBuffered, s.buffered.inMicroseconds);
        if (s.position.inMicroseconds < position) backwards = true;
        position = s.position.inMicroseconds;
        if (playing &&
            !s.inputClosed &&
            s.state == AudioState.buffering &&
            previous != s.state) {
          gaps++;
        }
        if (s.state == AudioState.playing) playing = true;
        previous = s.state;
      });
      final timer = Timer.periodic(const Duration(seconds: 30), (_) {
        record('playing', {
          'writes': writes,
          'positionUs': position,
          'maxBufferedUs': maxBuffered,
          'gaps': gaps,
        });
      });
      final wall = Stopwatch()..start();
      try {
        for (; writes < batches; writes++) {
          // 静音 ADTS 每批仅 99 字节。另按媒体时长限制预送，避免 8 KiB 队列
          // 在 EOF 时仍积压 30 多秒。保留与有声样本相同的 15 秒排空约束。
          if (!Platform.isWindows && writes * 384000 - position > 1500000) {
            await stream.snapshots
                .firstWhere(
                  (s) => writes * 384000 - s.position.inMicroseconds <= 1500000,
                )
                .timeout(const Duration(seconds: 5));
          }
          await stream.write(bytes).timeout(const Duration(seconds: 5));
          if (maxBuffered > 500000 || backwards) {
            throw StateError('Buffer or position invariant failed');
          }
        }
        if (!Platform.isWindows) {
          record('eof', {
            'writes': writes,
            'positionUs': position,
            'maxBufferedUs': maxBuffered,
            'gaps': gaps,
          });
        }
        await stream.endInput();
        final result = await stream.done.timeout(const Duration(seconds: 15));
        final end = stream.snapshot;
        record('drained', {
          'writes': writes,
          'positionUs': end.position.inMicroseconds,
          'maxBufferedUs': maxBuffered,
          'bufferedUs': end.buffered.inMicroseconds,
          'gaps': gaps,
          'wallUs': wall.elapsedMicroseconds,
          'outcome': result.outcome.name,
        });
        if (result.outcome != AudioOutcome.completed ||
            !playing ||
            backwards ||
            end.position.inMicroseconds != batches * 384000 ||
            end.buffered != Duration.zero ||
            maxBuffered > 500000) {
          throw StateError('Incomplete playback: ${result.error}');
        }
      } finally {
        timer.cancel();
      }
    } finally {
      await sub?.cancel();
      await player.dispose().timeout(const Duration(seconds: 5));
    }
    record('disposed', {});
    await Future<void>.delayed(const Duration(seconds: 35));
    if (mobile) {
      sampler?.cancel();
      await sampling;
      await channel.invokeMethod<void>('finishPerformance');
    }
    record('finished', {});
    exit(0);
  } catch (error, stack) {
    record('failed', {'error': error.toString(), 'stack': stack.toString()});
    exit(1);
  }
}
