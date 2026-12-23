// 真实桌面解码与重采样，只替换输出设备的回收时钟。
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../../packages/stream_audio_linux/tool/client_queue.dart' as probe;
import '../integration_test/support/sequence_probe.dart';

final class _Host extends DesktopAudio {
  _Host(SendPort port)
    : super('linux', (client) {
        probe.lib = DynamicLibrary.open(Platform.environment['CLIENT_LIB']!);
        runWorker(client, (input) {
          if (input.sampleRate != 48000 || input.channels != 1) {
            throw StateError('Expected 48 kHz mono');
          }
          return probe.Converter(
            aligned: true,
            channels: 1,
            capture: port.send,
          );
        }, null);
      }, () => true);
}

Future<Uint8List> play(
  Uint8List ogg, {
  required bool pause,
  bool split = false,
}) async {
  final original = StreamAudioPlatform.instance;
  final port = ReceivePort();
  final audio = port.cast<Uint8List>().first;
  final platform = SequenceProbe(_Host(port.sendPort));
  StreamAudioPlatform.instance = platform;
  final queue = await AudioSequence.create();
  final output = platform.output;
  var ends = 0;
  output.onEndInput = () => ends++;
  final accepted = Completer<void>();
  output.onBlockAck = (_, _, _, _) {
    if (!accepted.isCompleted) accepted.complete();
  };
  try {
    final format = PcmInput(sampleRate: 48000, channels: 1);
    if (split) await queue.pause();
    final head = await queue.openStream(format);
    final bytes = Uint8List.fromList(List.generate(1440, (i) => i % 251));
    final need = output.events.firstWhere(
      (e) => e.pcmInputNeededAtBytes == bytes.length,
    );
    late SequenceStream next;
    SequenceStream? middle;
    if (split) {
      // 暂停预填两段，第三段在前瞻通知到达前已经申请名额。
      await head.write(Uint8List.sublistView(bytes, 0, 480));
      await head.endInput();
      middle = await queue.openStream(format);
      await middle.write(Uint8List.sublistView(bytes, 480));
      await middle.endInput();
      final waiting = queue.openStream(const OggOpusInput());
      await queue.resume();
      expect((await need).position, Duration.zero);
      next = await waiting;
      expect((await head.done).outcome, AudioOutcome.completed);
    } else {
      await head.write(bytes);
      // 封口后立即登记后继，先不交付文件，确保第一段进入前瞻等待。
      final sealed = head.endInput();
      next = await queue.openStream(const OggOpusInput());
      await sealed;
      await need;
    }
    if (pause) {
      await queue.pause();
      await Future<void>.delayed(queue.buffers.resumeWatermark);
    }
    expect(ends, 0);
    await next.write(ogg);
    await next.endInput();
    await accepted.future;
    if (pause) await queue.resume();
    expect((await head.done).outcome, AudioOutcome.completed);
    if (middle != null) {
      expect((await middle.done).outcome, AudioOutcome.completed);
    }
    expect((await next.done).outcome, AudioOutcome.completed);
    expect(output.openCount, 1);
    expect(output.markCount, split ? 3 : 2);
    expect(ends, 1);
    return await audio;
  } finally {
    await queue.dispose();
    port.close();
    StreamAudioPlatform.instance = original;
  }
}

void main() {
  test(
    'queued Ogg keeps one output after early lookahead across two PCM marks',
    () async {
      final ogg = await File('assets/audio/opus_mono.ogg').readAsBytes();
      final reference = await play(ogg, pause: false);
      final split = await play(ogg, pause: false, split: true);
      expect(split.length, 13892 * 4);
      expect(split, reference);
    },
  );

  test(
    'delayed Ogg after paused PCM keeps continuous converted samples',
    () async {
      final ogg = await File('assets/audio/opus_mono.ogg').readAsBytes();
      final reference = await play(ogg, pause: false);
      final paused = await play(ogg, pause: true);
      // 720 帧 PCM 与 14400 帧 Opus 作为一条流转换，末帧向上取整。
      expect(reference.length, 13892 * 4);
      expect(paused, reference);
    },
  );
}
