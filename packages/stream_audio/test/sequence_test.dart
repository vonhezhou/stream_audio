import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'support/player_test_support.dart';

void main() {
  late AudioSequence sequence;
  late FakeConnection connection;
  final original = StreamAudioPlatform.instance;
  setUp(() async {
    final platform = FakePlatform();
    StreamAudioPlatform.instance = platform;
    sequence = await AudioSequence.create(
      buffers: AudioBufferLimits(maxWriteBytes: 4, inputCapacityBytes: 4),
    );
    connection = platform.connections.single;
  });
  tearDown(() async {
    await sequence.dispose();
    StreamAudioPlatform.instance = original;
  });
  test(
    'prefetch copies bytes and switches only after native completion',
    () async {
      final a = await sequence.openStream(const Mp3Input());
      final events = a.snapshots.toList();
      await a.write(Uint8List(2));
      await a.endInput();
      final b = await sequence.openStream(const AdtsInput());
      final bytes = Uint8List.fromList([1, 2]);
      await b.write(bytes);
      bytes[0] = 9;
      await b.endInput();
      expect(connection.opened, [1]);
      connection.emit(AudioState.completed);
      expect((await a.done).outcome, AudioOutcome.completed);
      expect(
        (await events).where((e) => e.state == AudioState.completed),
        hasLength(1),
      );
      await tick();
      expect(connection.received, [1, 2]);
      expect(connection.commands, ['endInput', 'endInput']);
      connection.emit(AudioState.completed, generation: 1);
      expect(sequence.currentStream, b);
      connection.emit(AudioState.completed);
      expect((await b.done).outcome, AudioOutcome.completed);
    },
  );
  test(
    'stop queued input releases backpressure without stopping paused head',
    () async {
      final a = await sequence.openStream(const Mp3Input());
      await a.write(Uint8List(2));
      await a.endInput();
      await sequence.pause();
      final b = await sequence.openStream(const Mp3Input());
      await b.write(Uint8List(4));
      final waiting = expectLater(
        b.write(Uint8List(1)),
        throwsA(code('cancelled')),
      );
      final updates = b.snapshots.toList();
      await b.stop();
      await waiting;
      expect((await updates).single.state, AudioState.stopped);
      expect(b.snapshot?.position, Duration.zero);
      expect(sequence.currentStream, a);
      expect(connection.commands, ['endInput', 'pause']);
    },
  );
  test(
    'cancelling a waiting open leaves both accepted streams intact',
    () async {
      final a = await sequence.openStream(const Mp3Input());
      await a.endInput();
      final b = await sequence.openStream(const Mp3Input());
      await b.endInput();
      final waiting = expectLater(
        sequence.openStream(const Mp3Input()),
        throwsA(code('cancelled')),
      );
      sequence.cancelPendingOpen();
      await waiting;
      await sequence.stop();
      expect((await a.done).outcome, AudioOutcome.stopped);
      expect((await b.done).outcome, AudioOutcome.stopped);
    },
  );
}
