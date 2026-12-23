import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../integration_test/support/desktop_wave.dart';
import '../integration_test/support/sequence_probe.dart';

// 只替换声卡。分帧、FFI、子解码器、提交确认与环形缓冲都使用生产代码。
class _Capture implements PcmOutput {
  _Capture(this.input);
  final PcmInput input;
  int submitted = 0;
  final clock = Stopwatch();
  int returned = 0;

  @override
  void submit(Uint8List bytes) {
    submitted += bytes.length;
    clock.start();
  }

  @override
  int collect() {
    final frames = clock.elapsedMicroseconds * input.sampleRate ~/ 1000000;
    final end = min(submitted, frames * input.bytesPerFrame);
    final n = end - returned;
    returned = end;
    return n;
  }

  @override
  void pause(bool paused) => paused ? clock.stop() : clock.start();
  @override
  void close() {}
}

// 首个 20 ms 块还在驱动手中，冻结时已经播放 241 帧。
class _PartialOutput extends _Capture implements PcmFreezeCursor {
  _PartialOutput(super.input);
  @override
  int collect() => 0;
  @override
  int frozenPrefixBytes(int returnedBytes) {
    if (clock.isRunning || returnedBytes != 0 || submitted < 482) {
      throw StateError('Unexpected driver state during withdrawal');
    }
    return 482;
  }
}

class _PartialDesktop extends DesktopAudio {
  _PartialDesktop(SendPort report)
    : super('test', (port) {
        var first = true;
        runWorker(port, (format) {
          final device = first ? _PartialOutput(format) : _Capture(format);
          first = false;
          return RecordingOutput(device, report);
        }, null);
      }, () => true);
}

// 仅驱动测试时钟与设备。模拟进度已归还 10 ms、尚未到下一次快照时丢失路由。
class _RouteOutput extends _Capture {
  _RouteOutput(super.input);

  int progress = 0;

  @override
  int collect() {
    final n = progress;
    progress = 0;
    return n;
  }

  @override
  void pause(bool paused) =>
      throw const AudioException('routeChanged', 'Moved');
}

class _RouteDesktop extends DesktopAudio {
  _RouteDesktop()
    : super('test', (client) {
        final commands = ReceivePort();
        late _RouteOutput device;
        final worker = Worker(
          client.send,
          (input) => device = _RouteOutput(input),
        );
        worker.clock.stop();
        client.send(commands.sendPort);
        commands.cast<Request>().listen((request) {
          if (request.$2 == 'pause') {
            device.progress = 480;
            worker.pump();
          }
          worker.handle(request);
          if (worker.pending != null) {
            device.progress = 480;
            worker.pump();
            worker.fail(const AudioException('routeChanged', 'Moved'));
          }
          if (request.$2 == 'dispose') commands.close();
        });
      }, () => true);
}

class _BrokenOutput extends _Capture {
  _BrokenOutput(super.input);

  @override
  void close() => throw const AudioException('nativeFailure', 'Reset failed');
}

class _Desktop extends DesktopAudio {
  _Desktop(SendPort report, {SendPort? notifications, bool failClose = false})
    : super('test', (port) {
        void Function(AudioException)? stale;
        void Function() watch(void Function(AudioException) fail) {
          final events = ReceivePort();
          notifications!.send(events.sendPort);
          events.listen((code) {
            final error = AudioException(
              code as String,
              'Test output unavailable',
            );
            fail(error);
            fail(error);
          });
          final old = stale;
          if (old != null) {
            // 已撤销监听器的迟到事件必须被上一代的 generation 挡住。
            scheduleMicrotask(
              () => old(const AudioException('routeChanged', 'Stale output')),
            );
          }
          return () {
            stale = fail;
            events.close();
            notifications.send('closed');
          };
        }

        runWorker(
          port,
          (format) => failClose
              ? _BrokenOutput(format)
              : RecordingOutput(_Capture(format), report),
          notifications == null ? null : watch,
        );
      }, () => true);
}

class _ExitingDesktop extends DesktopAudio {
  _ExitingDesktop()
    : super('test', (client) {
        final commands = ReceivePort();
        client.send(commands.sendPort);
        commands.listen((_) => commands.close());
      }, () => true);
}

void main() {
  late DesktopWave wave;
  setUp(() {
    wave = DesktopWave(_Desktop.new);
  });

  test(
    'worker exit releases sequence slots and rejects repeated opens',
    () async {
      StreamAudioPlatform.instance = _ExitingDesktop();
      final sequence = await AudioSequence.create();
      addTearDown(sequence.dispose);
      for (var i = 0; i < 3; i++) {
        await expectLater(
          sequence.openStream(const Mp3Input()),
          throwsA(
            isA<AudioException>().having(
              (e) => e.code,
              'code',
              'backendDisconnected',
            ),
          ),
        );
        expect(sequence.currentStream, isNull);
      }
    },
  );

  for (final blocked in [true, false]) {
    test(
      'route failure preserves progress before ${blocked ? "blocked write" : "pause"} reply',
      () async {
        StreamAudioPlatform.instance = _RouteDesktop();
        final player = await StreamAudioPlayer.create();
        addTearDown(player.dispose);
        const block = Duration(milliseconds: 20);
        final stream = await player.start(
          AudioStreamConfig(
            input: PcmInput(sampleRate: 24000, channels: 1),
            buffers: AudioBufferLimits(
              decodedCapacity: block,
              startupWatermark: block,
              resumeWatermark: block,
              inputCapacityBytes: 960,
              maxWriteBytes: 960,
            ),
          ),
        );
        final updates = stream.snapshots.toList();
        await stream.write(Uint8List(960));
        await stream.write(Uint8List(960));
        await expectLater(
          blocked ? stream.write(Uint8List(960)) : stream.pause(),
          throwsA(
            isA<AudioException>().having((e) => e.code, 'code', 'routeChanged'),
          ),
        );
        expect((await stream.done).error?.code, 'routeChanged');
        final failure = (await updates)
            .where((event) => event.state == AudioState.failed)
            .single;
        expect(failure.buffered, Duration.zero);
        expect(failure.position, const Duration(milliseconds: 10));
      },
    );
  }

  test(
    'failed close retains the final cursor before the next progress tick',
    () async {
      StreamAudioPlatform.instance = _Desktop(wave.report, failClose: true);
      final player = await StreamAudioPlayer.create();
      addTearDown(player.dispose);
      final stream = await player.start(
        AudioStreamConfig(
          input: PcmInput(sampleRate: 48000, channels: 1),
          startPaused: true,
        ),
      );
      final snapshots = stream.snapshots.toList();
      await stream.write(Uint8List(960));
      await stream.endInput();
      await stream.resume();
      expect((await stream.done).error?.code, 'nativeFailure');
      final terminal = (await snapshots)
          .where((event) => event.state == AudioState.failed)
          .single;
      expect(terminal.buffered, Duration.zero);
      expect(terminal.position, const Duration(milliseconds: 10));
    },
  );

  for (final routeChange in [false, true]) {
    test(
      'device close failure invalidates sequence (route=$routeChange)',
      () async {
        final routes = ReceivePort();
        addTearDown(routes.close);
        final listener = routes.first;
        final probe = SequenceProbe(
          _Desktop(
            wave.report,
            notifications: routes.sendPort,
            failClose: true,
          ),
        );
        StreamAudioPlatform.instance = probe;
        final sequence = await AudioSequence.create();
        addTearDown(sequence.dispose);
        if (routeChange) await sequence.pause();
        final first = await sequence.openStream(const Mp3Input());
        await first.write(await File('assets/audio/tone.mp3').readAsBytes());
        await first.endInput();
        final port = await listener as SendPort;
        final disconnected = throwsA(
          isA<AudioException>().having(
            (e) => e.code,
            'code',
            'backendDisconnected',
          ),
        );
        if (routeChange) {
          // 解码器名额已满。旧连接失效必须唤醒第三个请求，不能再分配解码器。
          final second = await sequence.openStream(const OggOpusInput());
          await second.write(
            await File('assets/audio/opus_mono.ogg').readAsBytes(),
          );
          await second.endInput();
          final waiting = expectLater(
            sequence.openStream(const Mp3Input()),
            disconnected,
          );
          expect(probe.output.decoderCount, 2);
          port.send('routeChanged');
          await waiting;
          expect((await second.done).error?.code, 'routeChanged');
        }
        final result = await first.done;
        expect(result.outcome, AudioOutcome.failed);
        expect(
          result.error?.code,
          routeChange ? 'routeChanged' : 'nativeFailure',
        );
        expect(sequence.needsRecreation, isTrue);
        await expectLater(sequence.openStream(const Mp3Input()), disconnected);
        expect(probe.output.decoderCount, routeChange ? 2 : 1);
        await expectLater(
          probe.output.factory.createDecoder((_, _) async {}),
          disconnected,
        );
      },
    );
  }

  for (final code in [
    'routeChanged',
    'mediaServicesReset',
    'audioInterrupted',
  ]) {
    test(
      'desktop $code fails both requests and isolates the replacement',
      () async {
        final mp3 = await File('assets/audio/tone.mp3').readAsBytes();
        final expected = await wave.baseline(const Mp3Input(), mp3);
        final routes = ReceivePort();
        final events = StreamIterator<dynamic>(routes);
        addTearDown(() async {
          await events.cancel();
          routes.close();
        });
        final probe = SequenceProbe(
          _Desktop(wave.report, notifications: routes.sendPort),
        );
        StreamAudioPlatform.instance = probe;
        final sequence = await AudioSequence.create();
        addTearDown(sequence.dispose);
        const deadline = Duration(seconds: 5);
        Future<dynamic> notification() async {
          expect(await events.moveNext().timeout(deadline), isTrue);
          return events.current;
        }

        Future<SequenceStream> add(
          ByteAudioInput input,
          Uint8List bytes,
        ) async {
          final stream = await sequence.openStream(input);
          await stream.write(bytes);
          await stream.endInput();
          return stream;
        }

        await sequence.pause();
        final full = probe.output.events.firstWhere(
          (event) =>
              event.state == AudioState.paused &&
              event.buffered == const Duration(milliseconds: 500),
        );
        final first = await add(
          const OggOpusInput(),
          await File('assets/audio/opus_mono.ogg').readAsBytes(),
        );
        final second = await add(
          const OggOpusInput(),
          await File('assets/audio/opus_independent_first.ogg').readAsBytes(),
        );
        await probe.output.successorSubmitted.future.timeout(deadline);
        await full.timeout(deadline);
        expect(probe.output.marked, [1]);
        // 两个 Ogg 共用已满输出，第三个请求尚未获得解码器。
        final waiting = add(const Mp3Input(), mp3);
        final notify = await notification() as SendPort;
        expect(probe.output.decoderCount, 2);
        notify.send(code);
        for (final stream in [first, second]) {
          final result = await stream.done.timeout(deadline);
          expect(result.outcome, AudioOutcome.failed);
          expect(result.error?.code, code);
          expect(stream.snapshot?.buffered, Duration.zero);
        }
        expect(await notification(), 'closed');
        expect(await wave.capture(), isEmpty);
        final replacement = await waiting.timeout(deadline);
        expect(probe.output.decoderCount, 3);
        expect(await notification(), isA<SendPort>());
        await probe.output.secondMark.future.timeout(deadline);
        expect(replacement.snapshot?.state, AudioState.paused);
        expect(replacement.snapshot?.position, Duration.zero);
        await sequence.resume();
        expect(
          (await replacement.done.timeout(deadline)).outcome,
          AudioOutcome.completed,
        );
        expect(await notification(), 'closed');
        expect(await wave.capture(), expected);
        expect(probe.output.opened, [1, 2]);
        expect(probe.output.marked, [1, 2]);
      },
    );
  }

  test(
    'late ADTS first block survives MP3 output drain byte for byte',
    () async {
      const mp3 = Mp3Input();
      const adts = AdtsInput();
      final first = await File('assets/audio/tone.mp3').readAsBytes();
      final next = await File('assets/audio/tone.aac').readAsBytes();
      final expectedFirst = await wave.baseline(mp3, first);
      final expectedNext = await wave.baseline(adts, next);
      final probe = SequenceProbe(StreamAudioPlatform.instance);
      StreamAudioPlatform.instance = probe;
      final sequence = await AudioSequence.create();
      addTearDown(sequence.dispose);
      final draining = Completer<void>();
      final release = Completer<void>();
      final received = Completer<void>();
      const deadline = Duration(seconds: 5);
      probe.output.beforeEndInput = (generation) async {
        if (generation != 1) return;
        draining.complete();
        await release.future;
      };
      probe.output.onSuccessorWrite = (_) {
        if (!received.isCompleted) received.complete();
      };

      await sequence.pause();
      final head = await sequence.openStream(mp3);
      await head.write(first);
      await head.endInput();
      final tail = await sequence.openStream(adts);
      // 保留真实文件边界，暂时只交一个字节，保证首块在旧输出决定排空后到达。
      await tail.write(Uint8List.sublistView(next, 0, 1));
      await sequence.resume();
      try {
        await draining.future.timeout(deadline);
        await tail.write(Uint8List.sublistView(next, 1));
        await tail.endInput();
        await received.future.timeout(deadline);
        expect(probe.output.successorSubmitted.isCompleted, isFalse);
        expect(probe.output.opened, [1]);
      } finally {
        release.complete();
      }
      for (final stream in [head, tail]) {
        expect(
          (await stream.done.timeout(deadline)).outcome,
          AudioOutcome.completed,
        );
      }
      expect(probe.output.opened, [1, 2]);
      expect(probe.output.marked, [1, 2]);
      expect(await wave.capture(), expectedFirst);
      expect(await wave.capture(), expectedNext);
    },
  );

  for (final stopHead in [true, false]) {
    test(
      'desktop preserves exact PCM under cancellation, stopHead=$stopHead',
      () async {
        final short = await File('assets/audio/opus_mono.ogg').readAsBytes();
        final long = await File('assets/audio/opus_independent_first.ogg')
            .readAsBytes();
        const input = OggOpusInput();
        final expected = await wave.baseline(input, stopHead ? long : short);
        final probe = SequenceProbe(StreamAudioPlatform.instance);
        StreamAudioPlatform.instance = probe;
        final sequence = await AudioSequence.create();
        addTearDown(sequence.dispose);
        await sequence.pause();
        final a = await sequence.openStream(input);
        await a.write(short);
        await a.endInput();
        final b = await sequence.openStream(input);
        await b.write(long);
        await b.endInput();
        await probe.output.successorSubmitted.future.timeout(
          const Duration(seconds: 3),
        );
        expect(probe.output.marked, [1]);
        final removed = stopHead ? a : b;
        final kept = stopHead ? b : a;
        await removed.stop();
        expect((await removed.done).outcome, AudioOutcome.stopped);
        await sequence.resume();
        expect(
          (await kept.done.timeout(const Duration(seconds: 5))).outcome,
          AudioOutcome.completed,
        );
        expect(await wave.capture(), isEmpty);
        final actual = await wave.capture();
        expect(actual.length, expected.length);
        expect(actual, expected);
        expect(probe.output.opened, [1, 2]);
      },
    );
  }
  test(
    'withdrawal keeps the unplayed tail of a partially consumed Ogg block',
    () async {
      const input = OggOpusInput();
      final data = await File('assets/audio/opus_mono.ogg').readAsBytes();
      final expected = await wave.baseline(input, data);
      final probe = SequenceProbe(_PartialDesktop(wave.report));
      StreamAudioPlatform.instance = probe;
      final sequence = await AudioSequence.create();
      addTearDown(sequence.dispose);
      final kept = await sequence.openStream(input);
      await kept.write(data);
      await kept.endInput();
      final removed = await sequence.openStream(
        PcmInput(sampleRate: 48000, channels: 1),
      );
      await removed.write(Uint8List(1920));
      await removed.endInput();
      await probe.output.secondMark.future.timeout(const Duration(seconds: 3));
      await removed.stop();
      expect((await removed.done).outcome, AudioOutcome.stopped);
      expect((await kept.done).outcome, AudioOutcome.completed);
      final before = await wave.capture();
      final after = await wave.capture();
      expect(before.length, greaterThan(expected.length));
      expect(after.length, expected.length - 482);
      expect([...before.take(482), ...after], expected);
      expect(kept.snapshot?.position, const Duration(milliseconds: 300));
    },
  );

  test('withdraw a submitted Ogg successor during playback', () async {
    await wave.compareWithdrawal(
      (name) => File('assets/audio/$name').readAsBytes(),
    );
  });

  test('desktop submits exact PCM across frame 11999', () => wave.comparePcm());
  for (final (a, b) in desktopPairs) {
    test('desktop PCM matches independent files ${a.$2} + ${b.$2}', () async {
      await wave.compare(
        a,
        b,
        (name) => File('assets/audio/$name').readAsBytes(),
      );
    });
  }
}
