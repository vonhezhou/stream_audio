// 长流从外部文件按块读取，避免把整个小时的样本计入常驻内存。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:stream_audio/stream_audio.dart';

final _clock = Stopwatch()..start();
void _log(String phase, Map<String, Object> fields) {
  final row = jsonEncode({
    'pid': pid,
    'elapsedMs': _clock.elapsedMilliseconds,
    'phase': phase,
    if (Platform.isLinux && phase == 'cycles') ...{
      'fds': Directory('/proc/self/fd').listSync().length,
      'threads': Directory('/proc/self/task').listSync().length,
      'rssBytes': ProcessInfo.currentRss,
    },
    ...fields,
  });
  File('playback.jsonl')
      .writeAsStringSync('$row\n', mode: FileMode.append, flush: true);
}

Future<void> _play(
  String kind,
  AudioInput input,
  List<Uint8List> packets,
) async {
  final player = await StreamAudioPlayer.create();
  StreamSubscription<AudioSnapshot>? sub;
  Timer? timer;
  try {
    final s = await player.start(
      AudioStreamConfig(
        input: input,
        buffers: AudioBufferLimits(
          maxWriteBytes: 8192,
          inputCapacityBytes: input is OpusPacketInput ? 65536 : 8192,
        ),
      ),
    );
    int position = 0, peak = 0, gaps = 0, writes = 0;
    bool playing = false, backwards = false;
    AudioState? last;
    sub = s.snapshots.listen((e) {
      peak = max(peak, e.buffered.inMicroseconds);
      if (position > e.position.inMicroseconds) backwards = true;
      position = e.position.inMicroseconds;
      if (e.state == AudioState.playing) playing = true;
      if (playing &&
          !e.inputClosed &&
          e.state == AudioState.buffering &&
          e.state != last) {
        gaps++;
      }
      last = e.state;
    });
    void sample(String phase) => _log(phase, {
      'kind': kind,
      'writes': writes,
      'positionUs': s.snapshot.position.inMicroseconds,
      'maxBufferedUs': peak,
      'gaps': gaps,
    });
    sample('start');
    timer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => sample('playing'),
    );
    if (input is OpusPacketInput) {
      for (; writes < 4000; writes++) {
        await s.writePackets(packets).timeout(const Duration(seconds: 5));
      }
    } else {
      final file = await File('../streams/long.$kind').open();
      try {
        while (true) {
          final chunk = await file.read(8192);
          if (chunk.isEmpty) break;
          await s.write(chunk).timeout(const Duration(seconds: 5));
          writes++;
        }
      } finally {
        await file.close();
      }
    }
    await s.endInput();
    final result = await s.done.timeout(const Duration(seconds: 15));
    sample('drained');
    final us = s.snapshot.position.inMicroseconds;
    // MPEG-2 有 50002 个完整帧，允许 MFT 的启动裁剪不超过一个 576 样本帧。
    final exact = input is Mp3Input
        ? (us >= 1200024000 && us <= 1200048000)
        : us == 1200000000;
    if (result.outcome != AudioOutcome.completed ||
        !exact ||
        !playing ||
        backwards ||
        peak > 500000 ||
        s.snapshot.buffered != Duration.zero) {
      throw StateError('$kind playback failed at $us: ${result.error}');
    }
  } finally {
    timer?.cancel();
    await sub?.cancel();
    await player.dispose().timeout(const Duration(seconds: 5));
  }
  _log('disposed', {'kind': kind});
}

Future<void> _cycles() async {
  final fixtures = <(AudioInput, Uint8List)>[];
  for (final (input, name) in <(AudioInput, String)>[
    (const Mp3Input(), 'tone.mp3'),
    (const AdtsInput(), 'tone.aac'),
    (const OggOpusInput(), 'opus_stereo.ogg'),
  ]) {
    fixtures.add((
      input,
      (await rootBundle.load('assets/audio/$name')).buffer.asUint8List(),
    ));
  }
  _log('cycles', {'count': 0});
  for (var i = 0; i < 300; i++) {
    final player = await StreamAudioPlayer.create();
    try {
      final (input, bytes) = fixtures[i % fixtures.length];
      final s = await player.start(
        AudioStreamConfig(input: input, startPaused: true),
      );
      await s.write(bytes).timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (i.isEven) {
        await s.stop().timeout(const Duration(seconds: 5));
      } else {
        await player.dispose().timeout(const Duration(seconds: 5));
      }
      final result = await s.done.timeout(const Duration(seconds: 5));
      if (result.outcome != AudioOutcome.stopped ||
          s.snapshot.position != Duration.zero) {
        throw StateError(
          'Unexpected paused cancellation $i: ${result.outcome}',
        );
      }
    } finally {
      await player.dispose().timeout(const Duration(seconds: 5));
    }
    if ((i + 1) % 50 == 0) _log('cycles', {'count': i + 1});
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    if (!kReleaseMode || !(Platform.isWindows || Platform.isLinux)) {
      throw StateError('Requires Windows or Linux Release');
    }
    final raw = (await rootBundle.load('assets/audio/opus_mono.packets')).buffer
        .asUint8List();
    final packets = <Uint8List>[];
    for (int i = 0; i < raw.length;) {
      final n = raw[i] | raw[i + 1] << 8;
      i += 2;
      packets.add(Uint8List.sublistView(raw, i, i + n));
      i += n;
    }
    await _cycles();
    await Future<void>.delayed(const Duration(seconds: 35));
    await _play('mp3', const Mp3Input(), packets);
    await _play('ogg', const OggOpusInput(), packets);
    await _play('packets', OpusPacketInput(channels: 1), packets);
    await Future<void>.delayed(const Duration(seconds: 35));
    _log('finished', {});
    exit(0);
  } catch (e, stack) {
    _log('failed', {'error': e.toString(), 'stack': stack.toString()});
    exit(1);
  }
}
