import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';

/// 只重放已采集的 PCM，不依赖供应商 SDK、网络或凭据。
Future<void> verifyCapturedPcm({
  required String provider,
  required String kind,
  required int expectedBytes,
  required int expectedChunks,
  bool? expectUnderrun,
  bool verifyBackpressure = false,
  AudioBufferLimits? buffers,
}) async {
  final base = 'assets/fixtures/$provider/$kind';
  final manifest = jsonDecode(
    await rootBundle.loadString('$base/manifest.json'),
  ) as Map<String, dynamic>;
  expect(manifest['provider'], provider);
  expect(manifest['format'], 'pcm');
  expect(manifest['sampleRateHz'], 24000);
  expect(manifest['channels'], 1);
  expect(manifest['bitsPerSample'], 16);
  expect(manifest['encoding'], 'signedInt');
  final entries = (manifest['chunks'] as List).cast<Map<String, dynamic>>();
  expect(entries.length, expectedChunks);
  expect(entries.first['arrivalOffsetMs'], 0);
  final chunks = <Uint8List>[];
  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    if (i > 0) {
      expect(
        entry['arrivalOffsetMs'],
        greaterThanOrEqualTo(entries[i - 1]['arrivalOffsetMs']),
      );
    }
    final data = await rootBundle.load('$base/${entry['file']}');
    chunks.add(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
  }
  expect(chunks.fold<int>(0, (n, b) => n + b.length), expectedBytes);
  expect(expectedBytes % 2, 0);
  final expectedDurationUs = expectedBytes ~/ 2 * 1000000 ~/ 24000;
  if (manifest.containsKey('durationMs')) {
    expect(manifest['durationMs'], expectedDurationUs ~/ 1000);
  }

  final player = await StreamAudioPlayer.create();
  StreamSubscription<AudioSnapshot>? subscription;
  try {
    final stream = await player.start(
      AudioStreamConfig(
        input: PcmInput(sampleRate: 24000, channels: 1),
        buffers: buffers,
      ),
    );
    final snapshots = <AudioSnapshot>[];
    subscription = stream.snapshots.listen(snapshots.add);
    final watch = Stopwatch()..start();
    for (var i = 0; i < chunks.length; i++) {
      final target = entries[i]['arrivalOffsetMs'] as int;
      final delay = target - watch.elapsedMilliseconds;
      if (delay > 0) {
        await Future<void>.delayed(Duration(milliseconds: delay));
      }
      // 顺序等待写入；背压超过目标时间时立即发送下一块，不并发堆积待写请求。
      await stream.write(chunks[i]).timeout(const Duration(seconds: 5));
    }
    final feedElapsedUs = watch.elapsedMicroseconds;
    await stream.endInput();
    final result = await stream.done.timeout(const Duration(seconds: 15));
    expect(result.outcome, AudioOutcome.completed);
    expect(result.error, isNull);
    expect(stream.snapshot.position.inMicroseconds, expectedDurationUs);
    expect(stream.snapshot.buffered, Duration.zero);
    expect(snapshots.where((s) => s.error != null), isEmpty);
    final maxBufferedUs =
        stream.config.buffers.inputCapacityBytes ~/ 2 * 1000000 ~/ 24000 +
        stream.config.buffers.decodedCapacity.inMicroseconds;
    var played = false;
    var waitingForRecovery = false;
    var underruns = 0;
    var recoveries = 0;
    var peakBufferedUs = 0;
    for (var i = 0; i < snapshots.length; i++) {
      final snapshot = snapshots[i];
      final bufferedUs = snapshot.buffered.inMicroseconds;
      expect(bufferedUs, inInclusiveRange(0, maxBufferedUs));
      if (bufferedUs > peakBufferedUs) peakBufferedUs = bufferedUs;
      if (i > 0) {
        expect(
          snapshot.position,
          greaterThanOrEqualTo(snapshots[i - 1].position),
        );
      }
      if (snapshot.state == AudioState.playing ||
          snapshot.state == AudioState.draining) {
        if (waitingForRecovery) recoveries++;
        waitingForRecovery = false;
        played = true;
      } else if (snapshot.state == AudioState.buffering &&
          played &&
          !waitingForRecovery) {
        underruns++;
        waitingForRecovery = true;
      }
    }
    expect(played, isTrue);
    expect(recoveries, underruns, reason: '播放后每次断粮都必须恢复');
    if (expectUnderrun != null) {
      expect(underruns, expectUnderrun ? greaterThan(0) : 0);
    }
    if (verifyBackpressure) {
      // 检查发送确实被有限容量限速，允许 100 ms 计时与事件调度误差。
      expect(
        feedElapsedUs,
        greaterThanOrEqualTo(expectedDurationUs - maxBufferedUs - 100000),
      );
    }
    debugPrint(
      '$provider/$kind: positionUs=$expectedDurationUs, '
      'feedUs=$feedElapsedUs, peakBufferedUs=$peakBufferedUs, '
      'underruns=$underruns, recoveries=$recoveries',
    );
  } finally {
    await subscription?.cancel();
    await player.dispose();
  }
}
