import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'aac_packets_test.dart' show splitAdts;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const notification = MethodChannel('dev.streamaudio/example-notifications');
  for (final signal in {
    'interruptionBegan': 'audioInterrupted',
    'routeChanged': 'routeChanged',
    'servicesLost': 'mediaServicesReset',
    'servicesReset': 'mediaServicesReset',
  }.entries) {
    for (final pair in [
      ['pcm', 'adts'],
      ['mp3', 'aacPackets'],
    ]) {
      testWidgets(
        'iOS ${signal.key} cancels ${pair.join("/")} once and permits restart',
        (_) async {
          final players = <StreamAudioPlayer>[];
          final streams = <AudioStream>[];
          final writes = <Future<void>>[];
          final terminals = [0, 0];
          final completed = [false, false];
          try {
            for (var i = 0; i < pair.length; i++) {
              final kind = pair[i];
              final player = await StreamAudioPlayer.create();
              players.add(player);
              var data = kind == 'pcm'
                  ? Uint8List(8192)
                  : (await rootBundle.load(
                      'assets/audio/tone.${kind == 'mp3' ? 'mp3' : 'aac'}',
                    )).buffer.asUint8List();
              if (kind == 'mp3' &&
                  data[0] == 73 &&
                  data[1] == 68 &&
                  data[2] == 51) {
                final tag =
                    10 +
                    (data[6] << 21) +
                    (data[7] << 14) +
                    (data[8] << 7) +
                    data[9];
                data = Uint8List.sublistView(data, tag);
              }
              final input = switch (kind) {
                'pcm' => PcmInput(sampleRate: 24000, channels: 1),
                'mp3' => const Mp3Input(),
                'aacPackets' => AacPacketInput(
                  audioSpecificConfig: Uint8List.fromList([0x13, 0x08]),
                ),
                _ => const AdtsInput(),
              };
              final stream = await player.start(
                AudioStreamConfig(
                  input: input,
                  startPaused: true,
                  buffers: AudioBufferLimits(
                    maxWriteBytes: 8192,
                    inputCapacityBytes: 8192,
                  ),
                ),
              );
              streams.add(stream);
              stream.snapshots.listen((s) {
                if ([
                  AudioState.failed,
                  AudioState.completed,
                  AudioState.stopped,
                ].contains(s.state)) {
                  terminals[i]++;
                }
              });
              stream.done.then((_) {
                completed[i] = true;
              });
              final packets = kind == 'aacPackets' ? splitAdts(data) : null;
              writes.add(() async {
                try {
                  for (var j = 0; j < 1000; j++) {
                    if (packets == null) {
                      await stream.write(data);
                    } else {
                      await stream.writePackets(packets);
                    }
                  }
                  fail('Paused input never blocked');
                } on AudioException catch (e) {
                  expect(e.code, anyOf(signal.value, 'cancelled'));
                }
              }());
            }
            await Future<void>.delayed(const Duration(milliseconds: 500));
            await notification.invokeMethod<void>('interruptionEnded');
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(
              completed,
              [false, false],
              reason: 'Interruption end must not fail or auto-resume paused streams',
            );
            expect(
              streams.map((s) => s.snapshot.position),
              everyElement(Duration.zero),
            );
            await notification.invokeMethod<void>(signal.key);
            for (final stream in streams) {
              final end = await stream.done.timeout(const Duration(seconds: 5));
              expect(end.outcome, AudioOutcome.failed);
              expect(end.error?.code, signal.value);
            }
            await Future.wait(writes).timeout(const Duration(seconds: 3));
            await notification.invokeMethod<void>(signal.key);
            await Future<void>.delayed(const Duration(milliseconds: 100));
            expect(terminals, [1, 1]);
            for (final player in players) {
              final next = await player.start(
                AudioStreamConfig(
                  input: PcmInput(sampleRate: 24000, channels: 1),
                ),
              );
              await next.write(Uint8List(4800));
              await next.endInput();
              expect(
                (await next.done.timeout(const Duration(seconds: 5))).outcome,
                AudioOutcome.completed,
              );
            }
          } finally {
            for (final player in players) {
              await player.dispose();
            }
            await Future.wait(writes).timeout(const Duration(seconds: 3));
          }
        },
        skip: !Platform.isIOS,
      );
    }
  }
}
