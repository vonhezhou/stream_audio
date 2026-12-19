// 必须在专用 XDG_RUNTIME_DIR 下运行，只终止测试自己创建的音频服务。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

const _limit = Duration(seconds: 5);

Future<Process> _launch(String name, List<String> args) async {
  final process = await Process.start(name, args);
  unawaited(process.stdout.drain<void>());
  unawaited(process.stderr.drain<void>());
  return process;
}

Future<void> _stop(Process process) async {
  process.kill();
  expect(await process.exitCode.timeout(_limit), 0);
}

Future<void> _ready() async {
  final clock = Stopwatch()..start();
  while ((await Process.run('pactl', ['get-default-sink'])).exitCode != 0) {
    if (clock.elapsed >= _limit) fail('Audio service did not start');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final pipeWire in [false, true]) {
    final name = pipeWire ? 'pipewire-pulse' : 'pulseaudio';
    testWidgets('$name disconnect fails active streams and allows reuse', (
      _,
    ) async {
      final runtime = Platform.environment['XDG_RUNTIME_DIR']!;
      expect(
        Platform.environment['PULSE_SERVER'],
        'unix:$runtime/pulse/native',
      );
      expect(
        FileSystemEntity.typeSync('$runtime/pulse/native'),
        FileSystemEntityType.notFound,
      );
      if (pipeWire) {
        final core = await _launch('pipewire', []);
        addTearDown(() => _stop(core));
        final manager = await _launch('wireplumber', []);
        addTearDown(() => _stop(manager));
      }
      Future<Process> start() async {
        final service = await _launch(
          name,
          pipeWire
              ? []
              : [
                  '--daemonize=no',
                  '--exit-idle-time=-1',
                  '-n',
                  '--load=module-native-protocol-unix',
                  '--load=module-null-sink sink_name=recovery',
                ],
        );
        try {
          await _ready();
          if (pipeWire) {
            final sink = await Process.run('pactl', [
              'load-module',
              'module-null-sink',
              'sink_name=recovery',
            ]);
            expect(sink.exitCode, 0, reason: sink.stderr.toString());
          }
          return service;
        } catch (_) {
          service.kill();
          rethrow;
        }
      }

      Process? server = await start();
      addTearDown(() async {
        if (server != null) await _stop(server);
      });
      final input = PcmInput(sampleRate: 24000, channels: 1);
      final player = await StreamAudioPlayer.create();
      addTearDown(player.dispose);
      final paused = await StreamAudioPlayer.create();
      addTearDown(paused.dispose);
      final config = AudioStreamConfig(input: input);
      final held = await paused.start(
        AudioStreamConfig(
          input: input,
          startPaused: true,
          buffers: AudioBufferLimits(
            inputCapacityBytes: 24000,
            maxWriteBytes: 24000,
          ),
        ),
      );
      final data = Uint8List(24000);
      await held.write(data);
      await held.write(data);
      var settled = false;
      final writer = held
          .write(data)
          .then<String?>(
            (_) => null,
            onError: (Object e) => (e as AudioException).code,
          )
          .whenComplete(() => settled = true);
      final active = await player.start(config);
      await active.write(Uint8List(48000));
      await active.snapshots
          .firstWhere(
            (s) => s.state == AudioState.playing && s.position > Duration.zero,
          )
          .timeout(_limit);
      expect(settled, isFalse);
      await _stop(server);
      server = null;
      for (final stream in [active, held]) {
        final result = await stream.done.timeout(_limit);
        expect(result.outcome, AudioOutcome.failed);
        expect(result.error?.code, 'mediaServicesReset');
        expect(stream.snapshot.buffered, Duration.zero);
      }
      expect(await writer.timeout(_limit), 'mediaServicesReset');
      expect((await StreamAudioPlayer.capabilities()).inputs, isEmpty);
      await expectLater(
        player.start(config).timeout(_limit),
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'nativeFailure'),
        ),
      );
      server = await start();
      expect((await StreamAudioPlayer.capabilities()).inputs, contains('pcm'));
      for (final p in [player, paused]) {
        final next = await p.start(config);
        await next.write(data);
        await next.endInput();
        expect(
          (await next.done.timeout(_limit)).outcome,
          AudioOutcome.completed,
        );
        expect(next.snapshot.position, const Duration(milliseconds: 500));
      }
    });
  }
}
