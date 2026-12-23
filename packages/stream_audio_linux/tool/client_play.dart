// 仅由 pulse_client_play.py 在私有空输出上调用。
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

import 'package:stream_audio_linux/src/pulse_output.dart';

import 'package:stream_audio_linux/src/resampler.dart';

import 'client_queue.dart' as probe;

Future<void> main(List<String> args) async {
  final env = Platform.environment;
  if (env['PULSE_SINK'] != 'converted' ||
      env['PULSE_SERVER'] != 'unix:${env['PULSE_RUNTIME_PATH']}/native') {
    throw StateError('Expected private server');
  }
  probe.lib = DynamicLibrary.open(args[0]);
  final bytes = File(args[1]).readAsBytesSync();
  final capacity = int.parse(args[2]);
  final direct = args[3] == 'direct';
  final input = PcmInput(sampleRate: 48000, channels: 2);
  final limits = AudioBufferLimits(
    decodedCapacity: Duration(
      microseconds: (capacity * 1000000 + 47999) ~/ 48000,
    ),
    startupWatermark: Duration.zero,
    resumeWatermark: Duration.zero,
  );
  final session = PulseSession();
  AudioException? error;
  final stop = session.watch((e) => error = e);
  try {
    final config = AudioStreamConfig(input: input, buffers: limits);
    final pressure = args.contains('--pressure');
    final deadline = pressure && env['SA_POLL_FULL_DELAY'] != '1';
    final device = pressure || args.contains('--configured-tail')
        ? session.openConfigured(input, config)
        : args.contains('--tiny')
        ? probe.Converter(
            aligned: true,
            device: session.open(PcmInput(sampleRate: 44100, channels: 2)),
            capacity: capacity,
          )
        : probe.openOutput(input, limits, session.open);
    int? need;
    final playback = Playback(
      1,
      input,
      config,
      device,
      (event) => need = event.pcmInputNeededAtBytes,
    );
    try {
      final watch = Stopwatch()..start();
      final cut = 1151 * 4;
      final chunks = [
        if (bytes.length > cut)
          DecodedWrite(Uint8List.sublistView(bytes, 0, cut)),
        DecodedWrite(
          Uint8List.sublistView(bytes, bytes.length > cut ? cut : 0),
        ),
      ];
      final trace = <List<int>>[];
      int next = 0, peak = 0, remaining = -1;
      final interruptions = <List<int>>[];
      var nextStop = 24000;
      while (true) {
        if (error case final failure?) throw failure;
        final begin = watch.elapsedMicroseconds;
        final now = begin ~/ 1000;
        final previous = playback.played;
        final queued = playback.scheduled;
        final done = playback.pump(
          now,
          afterCollect: (_) {
            while (next < chunks.length && playback.accept(chunks[next])) {
              next++;
              if (next == chunks.length && direct) {
                playback.end(now);
              } else {
                playback.markPcm(now);
              }
            }
          },
        );
        if (previous != playback.played || queued != playback.scheduled) {
          trace.add([
            now,
            playback.played ~/ 4,
            playback.scheduled ~/ 4,
            playback.length ~/ 4,
          ]);
        }
        final used = playback.scheduled + playback.length;
        if (used > capacity * 4) throw StateError('Exceeded capacity');
        if (used > peak) peak = used;
        if (!playback.eof &&
            next == chunks.length &&
            (need == bytes.length || playback.played == bytes.length)) {
          remaining = playback.scheduled ~/ 4;
          playback.end(now);
          continue;
        }
        if (done) break;
        if (pressure &&
            args[3] != 'sequence' &&
            interruptions.length < (args[3] == 'pause' ? 1 : 3) &&
            playback.played ~/ 4 >= nextStop) {
          final sink = device as ResampledOutput;
          final pause = args[3] == 'pause';
          final start = watch.elapsedMicroseconds;
          if (pause) playback.pause(true, watch.elapsedMilliseconds);
          final ack = sink.acknowledged;
          final sent = sink.emitted;
          if (pause) {
            await Future<void>.delayed(const Duration(milliseconds: 100));
            playback.pause(false, watch.elapsedMilliseconds);
          } else {
            sleep(const Duration(milliseconds: 6));
          }
          interruptions.add([ack, sent, watch.elapsedMicroseconds - start]);
          nextStop += 24000;
        }
        final delay = playback.delay(now) ?? 1;
        final wait = deadline
            ? playback.remainingDelay(
                delay,
                previous,
                watch.elapsedMicroseconds - begin,
              )
            : delay;
        await Future<void>.delayed(Duration(milliseconds: wait));
      }
      if (playback.played != bytes.length) throw StateError('Premature EOF');
      stdout.writeln(
        jsonEncode({
          'converted': device is ResampledOutput,
          if (pressure) 'interruptions': interruptions,
          if (deadline) 'deadline': true,
          'trace': trace,
          'played': playback.played ~/ 4,
          'peak': peak ~/ 4,
          'remaining': remaining,
          'ms': watch.elapsedMilliseconds,
        }),
      );
    } finally {
      playback.close();
    }
  } finally {
    stop();
  }
}
