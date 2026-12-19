import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/src/native_data.dart';

import 'support/desktop_decode.dart';

const control = MethodChannel('dev.streamaudio/control');

// Test-only observation of native counters/hashes; decoded audio never crosses Dart.
Future<Map<dynamic, dynamic>> decode(
  String kind,
  Uint8List data,
  int chunk, {
  Uint8List? asc,
  int? opusChannels,
  List<Uint8List>? packets,
  Duration? inputGap,
  bool verifyPlaybackStarvation = false,
  AudioBufferLimits? buffers,
  bool channelData = const bool.fromEnvironment('STREAM_AUDIO_CHANNEL_DATA'),
}) async {
  Map<dynamic, dynamic>? lastSnapshot;
  final playingWithProgress = Completer<void>();
  final playbackStarved = Completer<void>();
  final playbackRecovered = Completer<void>();
  var withholdingInput = false;
  var supplyResumed = false;
  final desktop = (Platform.isWindows || Platform.isLinux)
      ? DesktopDecodeProbe()
      : null;
  int? id;
  NativeAudioData? nativeData;
  if (desktop == null) {
    final reply = await control.invokeMethod<Object>('create', {
      'protocol': 1,
      'nativeData': !channelData,
    });
    id = reply is Map ? reply['playerId'] as int : reply as int;
    nativeData = reply is Map
        ? NativeAudioData(reply['dataOwner'] as int)
        : null;
    expect(
      nativeData != null,
      !channelData,
      reason: 'Requested data transport must be active',
    );
  }
  final ready = Completer<void>(),
      terminal = Completer<Map<dynamic, dynamic>>();
  final events =
      desktop?.events.stream ??
      EventChannel('dev.streamaudio/events/$id').receiveBroadcastStream();
  if (desktop != null) ready.complete();
  final subscription = events.listen((dynamic value) {
    final event = value as Map<dynamic, dynamic>;
    lastSnapshot = event;
    if (event['state'] == 'playing' && (event['positionUs'] as int? ?? 0) > 0) {
      if (!playingWithProgress.isCompleted) playingWithProgress.complete();
      if (supplyResumed && !playbackRecovered.isCompleted) {
        playbackRecovered.complete();
      }
    }
    if (withholdingInput &&
        event['state'] == 'buffering' &&
        (event['positionUs'] as int? ?? 0) > 0 &&
        !playbackStarved.isCompleted) {
      playbackStarved.complete();
    }
    if (event['type'] == 'ready') {
      if (!ready.isCompleted) ready.complete();
    } else if (['completed', 'failed'].contains(event['state']) &&
        !terminal.isCompleted) {
      terminal.complete(event);
    }
  });
  Future<void> call(
    String method, [
    Map<String, Object> extra = const {},
  ]) async {
    if (desktop != null) {
      return switch (method) {
        'write' => desktop.call('write', extra['bytes']),
        'writePackets' => desktop.call('write', extra['packets']),
        'endInput' => desktop.call('end'),
        'stop' => desktop.call('stop'),
        _ => throw StateError(method),
      };
    }
    int? token;
    if (nativeData != null && (method == 'write' || method == 'writePackets')) {
      final packets = method == 'writePackets';
      final chunks = packets
          ? extra['packets'] as List<Uint8List>
          : [extra['bytes'] as Uint8List];
      token = nativeData.publish(chunks);
      method = 'writeNative';
      extra = {
        'token': token,
        if (packets) 'lengths': chunks.map((c) => c.length).toList(),
      };
    }
    try {
      await control.invokeMethod<void>(method, {
        'playerId': id,
        'generation': 1,
        ...extra,
      });
    } finally {
      if (token != null) nativeData!.drop(token);
    }
  }

  try {
    await ready.future.timeout(const Duration(seconds: 5));
    final config = AudioStreamConfig(
      buffers: buffers,
      input: opusChannels != null
          ? OpusPacketInput(channels: opusChannels)
          : asc != null
          ? AacPacketInput(audioSpecificConfig: asc)
          : kind == 'oggOpus'
          ? const OggOpusInput()
          : kind == 'mp3'
          ? const Mp3Input()
          : const AdtsInput(),
    );
    if (desktop != null) {
      await desktop.call('open', config);
    } else {
      await call('open', {'config': config.toMessage()});
    }
    if (packets != null) {
      for (var i = 0; i < packets.length; i += chunk) {
        await call('writePackets', {
          'packets': packets.sublist(i, min(i + chunk, packets.length)),
        }).timeout(const Duration(seconds: 10));
      }
    }
    final random = Random(42);
    var gapInserted = false;
    for (var offset = 0; offset < data.length;) {
      final n = chunk == 0
          ? data.length
          : chunk < 0
          ? 1 + random.nextInt(511)
          : chunk;
      final end = min(data.length, offset + n);
      await call('write', {
        'bytes': Uint8List.sublistView(data, offset, end),
      }).timeout(const Duration(seconds: 10));
      offset = end;
      if (inputGap != null && !gapInserted && offset >= data.length ~/ 2) {
        gapInserted = true;
        if (verifyPlaybackStarvation) {
          // 先确认真实内容进度，再停供；不能把起播前 buffering 当作欠载。
          await playingWithProgress.future.timeout(const Duration(seconds: 5));
          withholdingInput = true;
        }
        await Future<void>.delayed(inputGap);
        if (verifyPlaybackStarvation) {
          expect(
            playbackStarved.isCompleted,
            true,
            reason: 'Expected post-start starvation: $lastSnapshot',
          );
          expect(lastSnapshot?['state'], 'buffering');
          expect(lastSnapshot?['bufferedUs'], 0);
          withholdingInput = false;
          supplyResumed = true;
        }
        expect(
          terminal.isCompleted,
          false,
          reason: 'Input starvation is not EOF',
        );
      }
    }
    if (verifyPlaybackStarvation) {
      // 续播必须发生在显式 EOF 之前，防止收齐后播放也被误算为恢复。
      await playbackRecovered.future.timeout(const Duration(seconds: 5));
    }
    await call('endInput');
    return await terminal.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () =>
          throw TimeoutException('Decoder did not complete: $lastSnapshot'),
    );
  } finally {
    await call('stop');
    await subscription.cancel();
    if (desktop != null) {
      await desktop.events.close();
    } else {
      await control.invokeMethod<void>('dispose', {'playerId': id});
    }
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final variant in ['mp3', 'adts', 'mp3_stereo', 'adts_stereo']) {
    final kind = variant.split('_').first;
    final stem = variant.endsWith('_stereo') ? 'tone_stereo' : 'tone';
    testWidgets(
      '$variant decoder output is invariant to whole, single-byte and random chunks',
      (_) async {
        final data = (await rootBundle.load(
          'assets/audio/$stem.${kind == 'mp3' ? 'mp3' : 'aac'}',
        )).buffer.asUint8List();
        Map<dynamic, dynamic>? baseline = await decode(
          kind,
          data,
          0,
          channelData: true,
        );
        for (final chunk in [0, 1, -1]) {
          final result = await decode(kind, data, chunk);
          expect(result['state'], 'completed', reason: '$result');
          expect(result['decodedFrames'], greaterThan(6000));
          expect(result['pcmPeak'], greaterThan(100));
          if (baseline != null) {
            expect(result['decodedFrames'], baseline['decodedFrames']);
            expect(result['pcmHash'], baseline['pcmHash']);
            expect(result['positionUs'], baseline['positionUs']);
          }
          baseline = result;
          // Keep codec-specific priming/frame counts in the validation log.
          // ignore: avoid_print
          print(
            '$variant chunk=$chunk frames=${result['decodedFrames']} hash=${result['pcmHash']} position=${result['positionUs']}',
          );
        }
      },
    );
    testWidgets(
      '$variant reports parser EOF behavior and rejects invalid input',
      (_) async {
        final data = (await rootBundle.load(
          'assets/audio/$stem.${kind == 'mp3' ? 'mp3' : 'aac'}',
        )).buffer.asUint8List();
        for (final bytes in [
          Uint8List.sublistView(data, 0, data.length - 1),
          Uint8List.fromList(List.filled(12, 0)),
        ]) {
          final player = await StreamAudioPlayer.create();
          try {
            final stream = await player.start(
              AudioStreamConfig(
                input: kind == 'oggOpus'
                    ? const OggOpusInput()
                    : kind == 'mp3'
                    ? const Mp3Input()
                    : const AdtsInput(),
              ),
            );
            try {
              await stream.write(bytes);
              await stream.endInput();
            } on AudioException catch (_) {
              /* Terminal event owns the diagnostic. */
            }
            final result = await stream.done.timeout(
              const Duration(seconds: 10),
            );
            if (bytes.length == data.length - 1 &&
                (Platform.isWindows || Platform.isLinux)) {
              expect(result.outcome, AudioOutcome.failed);
              expect(result.error?.code, 'truncatedInput');
            } else if (bytes.length == data.length - 1) {
              // The mature parsers tolerate a partial tail; this is not a claim
              // that every encoded frame has been validated or recovered.
              expect(result.outcome, AudioOutcome.completed);
            } else {
              expect(result.outcome, AudioOutcome.failed);
              expect(
                result.error!.code,
                anyOf('truncatedInput', 'malformedInput'),
              );
            }
          } finally {
            await player.dispose();
          }
        }
      },
    );
  }
  for (final kind in ['mp3', 'adts']) {
    testWidgets('$kind resumes after 200ms, 1s and 2s input gaps', (_) async {
      final data = (await rootBundle.load(
        'assets/audio/tone.${kind == 'mp3' ? 'mp3' : 'aac'}',
      )).buffer.asUint8List();
      final baseline = await decode(kind, data, 127);
      for (final milliseconds in [200, 1000, 2000]) {
        final actual = await decode(
          kind,
          data,
          127,
          inputGap: Duration(milliseconds: milliseconds),
        );
        expect(actual['state'], 'completed');
        expect(actual['decodedFrames'], baseline['decodedFrames']);
        expect(actual['pcmHash'], baseline['pcmHash']);
        expect(actual['positionUs'], baseline['positionUs']);
      }
    });
  }
  testWidgets('compressed empty paused EOF completes and paused writes cancel', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      var s = await player.start(
        AudioStreamConfig(input: const Mp3Input(), startPaused: true),
      );
      await s.endInput();
      expect((await s.done).outcome, AudioOutcome.completed);
      s = await player.start(
        AudioStreamConfig(
          input: const AdtsInput(),
          startPaused: true,
          buffers: AudioBufferLimits(
            maxWriteBytes: 8192,
            inputCapacityBytes: 8192,
          ),
        ),
      );
      // Repeated valid frames fill the bounded paused decoder/output pipeline.
      final source = (await rootBundle.load('assets/audio/tone.aac')).buffer
          .asUint8List();
      var stopped = false;
      final writing = () async {
        try {
          for (var i = 0; i < 100; i++) {
            await s.write(source);
          }
        } on AudioException catch (e) {
          expect(e.code, 'cancelled');
          stopped = true;
        }
      }();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(s.snapshot.position, Duration.zero);
      expect(s.snapshot.buffered.inMicroseconds, lessThanOrEqualTo(500000));
      await s.stop();
      await writing.timeout(const Duration(seconds: 3));
      expect(stopped, true);
    } finally {
      await player.dispose();
    }
  });
}
