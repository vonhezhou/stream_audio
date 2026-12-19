// 仅在隔离的 PulseAudio 服务运行。只读取指定虚拟输出，避免录到麦克风。
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_example/fixtures/pcm_tone.dart';

import 'aac_packets_test.dart' show splitAdts;
import 'opus_packets_test.dart' show opusFixture;

Future<Uint8List> _load(String name) async =>
    (await rootBundle.load('assets/audio/$name')).buffer.asUint8List();

// 100 ms 窗口包含整数个 440 / 660 Hz 周期，排除录制启动时的静音。
double _peak(Int16List data, int channel, int frequency) {
  var peak = 0.0;
  for (var i = 0; i + 9600 <= data.length; i += 4800) {
    var x = 0.0, y = 0.0;
    for (var j = 0; j < 4800; j++) {
      final angle = 2 * pi * frequency * j / 48000;
      final sample = data[i + 2 * j + channel];
      x += sample * cos(angle);
      y += sample * sin(angle);
    }
    peak = max(peak, sqrt(x * x + y * y) / 2400);
  }
  return peak;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('six inputs reach the virtual sink with correct channels', (
    _,
  ) async {
    final sink = await Process.run('pactl', ['get-default-sink']);
    expect(sink.stdout.toString().trim(), 'sa1');
    final recorder = await Process.start('parec', [
      '--device=sa1.monitor',
      '--latency-msec=10',
      '--rate=48000',
      '--channels=2',
      '--format=s16le',
    ]);
    final recording = BytesBuilder();
    final ready = Completer<void>();
    final subscription = recorder.stdout.listen((bytes) {
      recording.add(bytes);
      if (!ready.isCompleted) ready.complete();
    });
    addTearDown(() async {
      recorder.kill();
      await subscription.cancel();
      await recorder.exitCode;
    });
    final player = await StreamAudioPlayer.create();
    addTearDown(player.dispose);
    await ready.future.timeout(const Duration(seconds: 5));
    final aac = await _load('tone_stereo.aac');
    for (final (input, data, stereo) in <(AudioInput, Object, bool)>[
      (PcmInput(sampleRate: 24000, channels: 1), pcmTone(), false),
      (const Mp3Input(), await _load('tone_stereo.mp3'), true),
      (const AdtsInput(), aac, true),
      (
        AacPacketInput(audioSpecificConfig: Uint8List.fromList([0x11, 0x90])),
        splitAdts(aac),
        true,
      ),
      (const OggOpusInput(), await _load('opus_mono.ogg'), false),
      (OpusPacketInput(channels: 1), await opusFixture(1), false),
    ]) {
      recording.clear();
      final s = await player.start(AudioStreamConfig(input: input));
      if (data is Uint8List) {
        await s.write(data);
      } else {
        await s.writePackets(data as List<Uint8List>);
      }
      await s.endInput();
      expect(
        (await s.done.timeout(const Duration(seconds: 5))).outcome,
        AudioOutcome.completed,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final samples = Int16List.sublistView(recording.takeBytes());
      final peaks = [
        for (final c in [0, 1])
          for (final hz in [440, 660]) _peak(samples, c, hz).round(),
      ];
      // ignore: avoid_print
      print('MONITOR ${input.runtimeType} $peaks');
      expect(peaks[0], greaterThan(500));
      expect(peaks[1], lessThan(500));
      expect(peaks[stereo ? 3 : 2], greaterThan(500));
      expect(peaks[stereo ? 2 : 3], lessThan(500));
    }
  });
}
