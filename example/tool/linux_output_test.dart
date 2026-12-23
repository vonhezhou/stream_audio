// 仅由 pulse_production.py 驱动，实际播放使用正式 Linux 插件注册入口。
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_linux/stream_audio_linux.dart';

import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../../packages/stream_audio_linux/tool/client_queue.dart' as conversion;
import '../integration_test/support/desktop_wave.dart';
import '../integration_test/support/sequence_probe.dart';

final class _Immediate implements PcmOutput {
  int pending = 0;
  @override
  int collect() {
    final n = pending;
    pending = 0;
    return n;
  }

  @override
  void submit(Uint8List bytes) => pending += bytes.length;
  @override
  void pause(bool paused) {}
  @override
  void close() {}
}

class _Baseline extends DesktopAudio {
  _Baseline(SendPort report)
    : super('test', (port) {
        runWorker(port, (format) {
          if (format.sampleRate != 48000 || format.channels != 2) {
            throw StateError('Wrong decoder output format');
          }
          return RecordingOutput(_Immediate(), report);
        }, null);
      }, () => true);
}

void main() {
  final env = Platform.environment;
  if (env['PULSE_SINK'] != 'converted' ||
      env['PULSE_SERVER'] != 'unix:${env['PULSE_RUNTIME_PATH']}/native') {
    throw StateError('Expected private server');
  }
  test('production stream and sequence', () async {
    final rate = int.parse(env['CLIENT_RATE'] ?? '48000');
    final channels = int.parse(env['CLIENT_CHANNELS'] ?? '2');
    final limit = int.tryParse(env['CLIENT_CAPACITY_US'] ?? '');
    final capacity = limit == null ? null : Duration(microseconds: limit);
    final watermark = env['CLIENT_FIXED_WATERMARK'] == '1'
        ? const Duration(milliseconds: 15)
        : null;
    final buffers = capacity == null
        ? null
        : AudioBufferLimits(
            decodedCapacity: capacity,
            startupWatermark: watermark ?? capacity,
            resumeWatermark: watermark ?? capacity,
          );
    final wave = DesktopWave(_Baseline.new);
    final decoded = BytesBuilder();
    final frames = <int>[];
    final inputs = <(ByteAudioInput, Uint8List)>[];
    final root = env['CLIENT_ROOT']!;
    for (final name in env['CLIENT_FILES']!.split(',')) {
      final bytes = File('$root/$name').readAsBytesSync();
      final ByteAudioInput format = switch (name.split('.').last) {
        'mp3' => const Mp3Input(),
        'aac' => const AdtsInput(),
        'ogg' => const OggOpusInput(),
        _ => PcmInput(sampleRate: rate, channels: channels),
      };
      inputs.add((format, bytes));
      final pcm = format is PcmInput
          ? bytes
          : await wave.baseline(format, bytes);
      frames.add(pcm.length ~/ (channels * 2));
      decoded.add(pcm);
    }
    File('$root/expected.pcm').writeAsBytesSync(decoded.takeBytes());
    final warm = env['SA_FLUSH_WARM'];
    if (warm != null) {
      // 独立离线库和立即回收输出，不向实际设备提交样本或改变其滤波状态。
      expect(warm, anyOf('submit', 'finish'));
      final sink = _Immediate();
      final output = conversion.ResampledOutput(
        conversion.ResamplerBindings(DynamicLibrary.open(env['CLIENT_LIB']!)),
        sink,
      );
      try {
        output.submit(Uint8List(160 * 4));
        expect(sink.pending, inExclusiveRange(0, 147 * 4));
        if (warm == 'finish') {
          output.finish();
          expect(sink.pending, 147 * 4);
        }
      } finally {
        output.close();
      }
    }
    StreamAudioLinux.registerWith();
    Future<void> send(
      Uint8List bytes,
      Future<void> Function(Uint8List) write, {
      int chunk = 317,
    }) async {
      for (int i = 0; i < bytes.length; i += chunk) {
        await write(
          Uint8List.sublistView(bytes, i, (i + chunk).clamp(0, bytes.length)),
        );
      }
    }

    if (inputs.length == 1) {
      final player = await StreamAudioPlayer.create();
      addTearDown(player.dispose);
      final (format, bytes) = inputs.single;
      final stream = await player.start(
        AudioStreamConfig(input: format, buffers: buffers),
      );
      await send(bytes, stream.write);
      await stream.endInput();
      final result = await stream.done;
      expect(
        result.outcome,
        AudioOutcome.completed,
        reason: result.error.toString(),
      );
    } else {
      final probe = SequenceProbe(StreamAudioPlatform.instance);
      StreamAudioPlatform.instance = probe;
      addTearDown(() => StreamAudioPlatform.instance = probe.backend);
      final prefetch = env['CLIENT_PREFETCH_DECODER'] == '1';
      final queue = await AudioSequence.create(
        buffers: buffers,
        prefetchThirdPcm: true,
        prefetchDecoderAfterPcm: prefetch,
      );
      addTearDown(queue.dispose);
      final blocks = <List<int>>[];
      final submissions = <int>[];
      final starts = <int>[];
      final markers = <int>[];
      final ends = <int>[];
      final needs = <List<int>>[];
      if (env['SA_CODEC_TRACE'] == '1') {
        final subscription = probe.output.events.listen((event) {
          if (event.pcmInputNeededAtBytes case final bytes?) {
            needs.add([
              bytes,
              DateTime.now().microsecondsSinceEpoch,
              event.buffered.inMicroseconds,
            ]);
          }
        });
        addTearDown(subscription.cancel);
        probe.output.onFirstSubmit = (decoder, time) {
          if (decoder != submissions.length + 1) {
            throw StateError(
              'Unexpected first submission from decoder $decoder',
            );
          }
          submissions.add(time);
        };
        if (env['SA_NEED_FIRST'] == '1') {
          // 只延后最后一次回执，不改真实设备通知或写入顺序。
          final total = frames.reduce((a, b) => a + b) * channels * 2;
          final need = probe.output.events
              .firstWhere((event) => event.pcmInputNeededAtBytes == total)
              .then<void>((_) {});
          probe.output.beforeMarkAck = (n) => n == frames.length ? need : null;
        }
        probe.output.onMarkStart = () =>
            starts.add(DateTime.now().microsecondsSinceEpoch);
        probe.output.onMark = (_) =>
            markers.add(DateTime.now().microsecondsSinceEpoch);
        probe.output.onEndInput = () =>
            ends.add(DateTime.now().microsecondsSinceEpoch);
        probe.output.onBlockAck = (decoder, bytes, begin, end) {
          blocks.add([decoder, bytes ~/ (channels * 2), begin, end]);
        };
      }
      final streams = <SequenceStream>[];
      final waiting = env['CLIENT_WAITING_OGG'] == '1';
      final chunk = waiting
          ? int.tryParse(env['CLIENT_WAITING_CHUNK'] ?? '')
          : null;
      final traceSlot = env['SA_SLOT_TRACE'] == '1';
      final times = <String, int>{};
      int now() => DateTime.now().microsecondsSinceEpoch;
      if (chunk != null) {
        expect(chunk, inInclusiveRange(1, queue.buffers.maxWriteBytes));
        probe.output.onDecoderRequest = () => times['slot'] = now();
        probe.output.onFirstSubmit = (_, t) => times['submit'] = t;
        probe.output.onBlockAck = (_, _, start, end) {
          times.putIfAbsent('block', () => start);
          times.putIfAbsent('ack', () => end);
        };
      }
      int? needPositionUs;
      if (waiting) await queue.pause();
      for (final (format, bytes) in inputs) {
        final opening = queue.openStream(format);
        if (waiting && streams.length == 2) {
          // 首段完成前就要收到两段的前瞻通知，才能覆盖释放名额时的排空竞态。
          final boundary = (frames[0] + frames[1]) * channels * 2;
          final need = probe.output.events.firstWhere(
            (event) => event.pcmInputNeededAtBytes == boundary,
          );
          final credits = traceSlot
              ? probe.output.events.listen((event) {
                  if (event.pcmInputNeededAtBytes == boundary) {
                    times.putIfAbsent('need', now);
                  }
                  if (event.position.inMicroseconds >=
                      frames.first * 1000000 ~/ rate) {
                    times.putIfAbsent('credit', now);
                  }
                })
              : null;
          if (credits != null) {
            addTearDown(credits.cancel);
            probe.output.onEndInput = () => times.putIfAbsent('eof', now);
          }
          if (env['CLIENT_PREPARE_OGG'] == '1') {
            expect(
              traceSlot && chunk != null && format is OggOpusInput,
              isTrue,
            );
            expect(probe.output.decoderCount, 0);
            DecodedBlock? receive;
            times['prepare'] = now();
            final decoder = await probe.output.factory.createDecoder(
              (pcm, count) => receive!(pcm, count),
            );
            addTearDown(() async {
              if (receive == null) await decoder.dispose();
            });
            final earlyEvents = <AudioPlatformEvent>[];
            final guard = decoder.events.listen((event) {
              if (receive == null) earlyEvents.add(event);
            });
            addTearDown(guard.cancel);
            await decoder.open(
              1,
              AudioStreamConfig(input: format, buffers: queue.buffers),
            );
            times['prepared'] = now();
            probe.output.preparedConnection = (callback) async {
              expect(receive, isNull);
              expect(earlyEvents, isEmpty);
              receive = callback;
              return decoder;
            };
          }
          await queue.resume();
          needPositionUs = (await need).position.inMicroseconds;
          if (chunk != null && !traceSlot) times['need'] = now();
          expect(needPositionUs, lessThan(frames.first * 1000000 ~/ rate));
        }
        final item = await opening;
        streams.add(item);
        if (chunk != null && format is OggOpusInput) {
          times['opened'] = now();
          if (times.containsKey('prepared')) {
            expect(times['prepared']!, lessThanOrEqualTo(times['need']!));
            expect(probe.output.decoderCount, 1);
          }
          await send(bytes, item.write, chunk: chunk);
        } else {
          await send(bytes, item.write);
        }
        await item.endInput();
      }
      for (final stream in streams) {
        final result = await stream.done;
        expect(
          result.outcome,
          AudioOutcome.completed,
          reason: result.error.toString(),
        );
      }
      final positions = streams
          .map((s) => s.snapshot?.position.inMicroseconds)
          .toList();
      final output = probe.output;
      if (chunk != null) {
        final stages = [
          if (prefetch) ...['slot', 'need'] else ...['need', 'slot'],
          'opened',
          'block',
          'submit',
          'ack',
        ];
        for (var i = 1; i < stages.length; i++) {
          expect(
            times[stages[i]]!,
            greaterThanOrEqualTo(times[stages[i - 1]]!),
          );
        }
      }
      File('$root/sequence.json').writeAsStringSync(
        jsonEncode({
          'frames': frames,
          'flushWarm': ?warm,
          'needPositionUs': ?needPositionUs,
          if (chunk != null) ...{
            if (traceSlot) 'needWallUs': times['need'],
            'oggChunk': chunk,
            if (prefetch) 'prefetchDecoderAfterPcm': true,
            'oggBytes': inputs.last.$2.length,
            'fromNeedUs': times.map(
              (key, t) => MapEntry(key, t - times['need']!),
            ),
          },
          'decodedUs': queue.buffers.decodedCapacity.inMicroseconds,
          'startupUs': queue.buffers.startupWatermark.inMicroseconds,
          'resumeUs': queue.buffers.resumeWatermark.inMicroseconds,
          if (blocks.isNotEmpty) ...{
            'blocks': blocks,
            'markStartUs': starts,
            'markerUs': markers,
            'firstSubmitUs': submissions,
            'endUs': ends,
            'needs': needs,
          },
          'positionsUs': positions,
          'opens': output.openCount,
          'marks': output.marked,
          'decoders': output.decoderCount,
        }),
      );
      expect(output.openCount, 1);
      expect(output.formats, [(rate, channels)]);
      expect(output.marked, List.filled(inputs.length, output.opened.single));
      expect(
        output.decoderCount,
        inputs.where((item) => item.$1 is! PcmInput).length,
      );
      expect(
        positions,
        frames.map((count) => count * 1000000 ~/ rate).toList(),
      );
    }
  });
}
