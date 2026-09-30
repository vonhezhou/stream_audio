import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

class FakePlatform extends StreamAudioPlatform {
  final connections = <FakeConnection>[];
  @override
  Future<AudioConnection> create() async {
    final connection = FakeConnection();
    connections.add(connection);
    return connection;
  }
}

class FakeConnection extends AudioConnection {
  final controller = StreamController<AudioPlatformEvent>.broadcast(sync: true);
  final opened = <int>[];
  final commands = <String>[];
  Uint8List? received;
  List<Uint8List>? packets;
  Completer<void>? openGate, writeGate, stopGate, endGate, controlGate;
  Object? openError;
  @override
  Stream<AudioPlatformEvent> get events => controller.stream;
  @override
  Future<void> open(int generation, AudioStreamConfig config) async {
    opened.add(generation);
    if (openError != null) throw openError!;
    await openGate?.future;
  }

  @override
  Future<void> write(int generation, Uint8List bytes) async {
    received = bytes;
    await writeGate?.future;
  }

  @override
  Future<void> writePackets(int generation, List<Uint8List> bytes) async {
    packets = bytes;
    await writeGate?.future;
  }

  @override
  Future<void> pause(int generation) async {
    commands.add('pause');
    await controlGate?.future;
  }

  @override
  Future<void> resume(int generation) async {
    commands.add('resume');
    await controlGate?.future;
  }

  @override
  Future<void> endInput(int generation) async {
    commands.add('endInput');
    await endGate?.future;
  }

  @override
  Future<void> stop(int generation) async {
    commands.add('stop');
    await stopGate?.future;
  }

  @override
  Future<void> dispose() async {
    commands.add('dispose');
    await controller.close();
  }

  void emit(AudioState state, {int? generation, AudioException? error}) =>
      controller.add(
        AudioPlatformEvent(
          generation: generation ?? opened.last,
          state: state,
          error: error,
        ),
      );
}

Matcher code(String code) =>
    isA<AudioException>().having((e) => e.code, 'code', code);
Future<void> tick() => Future<void>.delayed(Duration.zero);
AudioStreamConfig pcm({bool paused = false, AudioBufferLimits? limits}) =>
    AudioStreamConfig(
      input: PcmInput(sampleRate: 24000, channels: 1),
      startPaused: paused,
      buffers: limits,
    );

void main() {
  late StreamAudioPlatform original;
  late FakePlatform platform;
  late StreamAudioPlayer player;
  late FakeConnection connection;
  setUp(() async {
    original = StreamAudioPlatform.instance;
    platform = FakePlatform();
    StreamAudioPlatform.instance = platform;
    player = await StreamAudioPlayer.create();
    connection = platform.connections.single;
  });
  tearDown(() async {
    await player.dispose();
    StreamAudioPlatform.instance = original;
  });

  test(
    'copies input immediately and rejects concurrent or oversized writes',
    () async {
      final stream = await player.start(
        pcm(limits: AudioBufferLimits(maxWriteBytes: 4)),
      );
      connection.writeGate = Completer<void>();
      final bytes = Uint8List.fromList([1, 2, 3]);
      final pending = stream.write(bytes);
      bytes.fillRange(0, bytes.length, 9);
      expect(connection.received, [1, 2, 3]);
      expect(() => stream.write(Uint8List(1)), throwsA(code('busy')));
      connection.writeGate!.complete();
      await pending;
      expect(() => stream.write(Uint8List(5)), throwsA(code('inputTooLarge')));
      expect(stream.snapshot.state, AudioState.buffering);
    },
  );

  test('pause plus full queue can stop and release a waiting write', () async {
    final stream = await player.start(pcm(paused: true));
    connection.writeGate = Completer<void>();
    final pending = expectLater(
      stream.write(Uint8List(4)),
      throwsA(code('cancelled')),
    );
    await stream.stop();
    await pending;
    expect((await stream.done).outcome, AudioOutcome.stopped);
    expect(connection.commands, ['stop']);
    // A late native response cannot change the winning terminal outcome.
    connection.writeGate!.completeError(
      const AudioException('nativeFailure', 'late error'),
    );
    await tick();
    expect(stream.snapshot.state, AudioState.stopped);
  });

  test('dispose cancels pending writes and is idempotent', () async {
    final stream = await player.start(pcm());
    connection.writeGate = Completer<void>();
    final waiting = expectLater(
      stream.write(Uint8List(2)),
      throwsA(code('cancelled')),
    );
    await Future.wait([player.dispose(), player.dispose()]);
    await waiting;
    expect(connection.commands.where((c) => c == 'dispose').length, 1);
    expect((await stream.done).outcome, AudioOutcome.stopped);
    await expectLater(player.start(pcm()), throwsA(code('disposed')));
  });

  test(
    'new stream waits for stop acknowledgement and ignores old events',
    () async {
      final first = await player.start(pcm());
      connection.stopGate = Completer<void>();
      final stopped = first.stop();
      final next = player.start(pcm());
      await tick();
      expect(connection.opened, [1]);
      connection.stopGate!.complete();
      await stopped;
      final second = await next;
      connection.emit(
        AudioState.failed,
        generation: 1,
        error: const AudioException('nativeFailure', 'stale'),
      );
      expect(second.snapshot.state, AudioState.buffering);
      expect(() => first.write(Uint8List(2)), throwsA(code('inputClosed')));
      expect(connection.opened, [1, 2]);
    },
  );

  test('failed stop prevents reuse of uncertain native state', () async {
    final stream = await player.start(pcm());
    connection.stopGate = Completer<void>();
    final stopped = expectLater(stream.stop(), throwsA(code('nativeFailure')));
    connection.stopGate!.completeError(
      const AudioException('nativeFailure', 'stop failed'),
    );
    await stopped;
    await expectLater(
      player.start(pcm()),
      throwsA(code('backendDisconnected')),
    );
  });

  test(
    'endInput preserves pause, closes writes, and is distinct from done',
    () async {
      final stream = await player.start(pcm(paused: true));
      await stream.write(Uint8List(2));
      await stream.endInput();
      await stream.endInput();
      expect(stream.snapshot.inputClosed, isTrue);
      expect(stream.snapshot.state, AudioState.paused);
      expect(connection.commands, ['endInput']);
      expect(() => stream.write(Uint8List(2)), throwsA(code('inputClosed')));
      var finished = false;
      unawaited(
        stream.done.then((_) {
          finished = true;
        }),
      );
      await tick();
      expect(finished, isFalse);
      await stream.resume();
      connection.emit(AudioState.completed);
      expect((await stream.done).outcome, AudioOutcome.completed);
    },
  );

  test('endInput rejects an outstanding write without closing input', () async {
    final stream = await player.start(pcm());
    connection.writeGate = Completer<void>();
    final writing = stream.write(Uint8List(1));
    expect(() => stream.endInput(), throwsA(code('busy')));
    expect(stream.snapshot.inputClosed, isFalse);
    connection.writeGate!.complete();
    await writing;
    await stream.endInput();
  });

  test('empty stream may complete before EOF acknowledgement', () async {
    final stream = await player.start(pcm(paused: true));
    connection.endGate = Completer<void>();
    final closing = stream.endInput();
    connection.emit(AudioState.completed);
    await closing;
    expect((await stream.done).outcome, AudioOutcome.completed);
    connection.endGate!.complete();
  });

  test(
    'only one terminal snapshot survives complete/stop/failure races',
    () async {
      final stream = await player.start(pcm());
      final snapshots = <AudioSnapshot>[];
      stream.snapshots.listen(snapshots.add);
      await stream.endInput();
      connection.emit(AudioState.completed);
      connection.emit(
        AudioState.failed,
        error: const AudioException('nativeFailure', 'late'),
      );
      await stream.stop();
      await tick();
      expect(snapshots.where((s) => s.state == AudioState.completed).length, 1);
      expect(
        snapshots.any(
          (s) => s.state == AudioState.failed || s.state == AudioState.stopped,
        ),
        isFalse,
      );
    },
  );

  test(
    'native failure cancels write and preserves diagnostic on done',
    () async {
      final stream = await player.start(pcm());
      connection.writeGate = Completer<void>();
      final pending = expectLater(
        stream.write(Uint8List(4)),
        throwsA(code('outputUnavailable')),
      );
      connection.emit(
        AudioState.failed,
        error: const AudioException('outputUnavailable', 'route lost'),
      );
      await pending;
      expect((await stream.done).error?.message, 'route lost');
    },
  );

  test('write failure invalidates native work before reuse', () async {
    final stream = await player.start(pcm());
    connection.writeGate = Completer<void>();
    connection.stopGate = Completer<void>();
    final pending = expectLater(
      stream.write(Uint8List(1)),
      throwsA(code('malformedInput')),
    );
    connection.writeGate!.completeError(
      const AudioException('malformedInput', 'bad frame'),
    );
    await pending;
    final next = player.start(pcm());
    await tick();
    expect(connection.opened, [1]);
    connection.stopGate!.complete();
    await next;
  });

  test('truncated EOF is failed, never completed', () async {
    final stream = await player.start(pcm());
    connection.endGate = Completer<void>();
    final ended = expectLater(
      stream.endInput(),
      throwsA(code('truncatedInput')),
    );
    connection.endGate!.completeError(
      const AudioException('truncatedInput', 'partial PCM frame'),
    );
    await ended;
    expect((await stream.done).outcome, AudioOutcome.failed);
  });

  test('pause intent is not overwritten by queued playing events', () async {
    final stream = await player.start(pcm());
    connection.controlGate = Completer<void>();
    final pausing = stream.pause();
    connection.emit(AudioState.playing);
    expect(stream.snapshot.state, AudioState.paused);
    connection.controlGate!.complete();
    await pausing;
  });

  test(
    'stop cancels pause without resurrecting state on a late reply',
    () async {
      final stream = await player.start(pcm());
      connection.controlGate = Completer<void>();
      final paused = expectLater(stream.pause(), throwsA(code('cancelled')));
      await stream.stop();
      await paused;
      connection.controlGate!.complete();
      await tick();
      expect(stream.snapshot.state, AudioState.stopped);
    },
  );

  test(
    'packet boundaries and ASC are owned copies with byte and count limits',
    () async {
      final asc = Uint8List.fromList([0x12, 0x10]);
      final input = AacPacketInput(audioSpecificConfig: asc);
      asc[0] = 0;
      expect(input.audioSpecificConfig, [0x12, 0x10]);
      expect(() => input.audioSpecificConfig[0] = 0, throwsUnsupportedError);
      final stream = await player.start(
        AudioStreamConfig(
          input: input,
          buffers: AudioBufferLimits(maxWriteBytes: 4, maxPacketsPerWrite: 2),
        ),
      );
      final data = [
        Uint8List.fromList([1]),
        Uint8List.fromList([2, 3]),
      ];
      final writing = stream.writePackets(data);
      data[0][0] = 9;
      data.clear();
      await writing;
      expect(connection.packets, [
        [1],
        [2, 3],
      ]);
      expect(() => stream.write(Uint8List(1)), throwsA(code('invalidInput')));
      expect(
        () => stream.writePackets([Uint8List(0)]),
        throwsA(code('invalidInput')),
      );
      expect(
        () => stream.writePackets([Uint8List(5)]),
        throwsA(code('inputTooLarge')),
      );
      expect(
        () => stream.writePackets(List.generate(3, (_) => Uint8List(1))),
        throwsA(code('inputTooLarge')),
      );
    },
  );

  test(
    'byte stream rejects packet input, empty write does not send data',
    () async {
      final stream = await player.start(pcm());
      expect(
        () => stream.writePackets([Uint8List(1)]),
        throwsA(code('invalidInput')),
      );
      await stream.write(Uint8List(0));
      expect(connection.received, isNull);
    },
  );

  test('players have independent lifecycles', () async {
    final other = await StreamAudioPlayer.create();
    try {
      final a = await player.start(pcm());
      final b = await other.start(pcm());
      await a.stop();
      expect(b.snapshot.state, AudioState.buffering);
      expect(platform.connections.last.commands, isEmpty);
    } finally {
      await other.dispose();
    }
  });

  test(
    'overlapping start is rejected and failed open is transactional',
    () async {
      connection.openError = const AudioException(
        'unsupportedFormat',
        'not implemented',
      );
      await expectLater(
        player.start(pcm()),
        throwsA(code('unsupportedFormat')),
      );
      connection.openError = null;
      await player.start(pcm());
      await expectLater(player.start(pcm()), throwsA(code('busy')));
    },
  );

  test('dispose during opening does not return a live stream', () async {
    connection.openGate = Completer<void>();
    final opening = expectLater(player.start(pcm()), throwsA(code('disposed')));
    await tick();
    await player.dispose();
    await opening;
    connection.openGate!.complete();
  });

  test(
    'premature completion is a protocol failure requiring a new player',
    () async {
      final stream = await player.start(pcm());
      connection.emit(AudioState.completed);
      expect((await stream.done).error?.code, 'protocol');
      await expectLater(
        player.start(pcm()),
        throwsA(code('backendDisconnected')),
      );
    },
  );

  test(
    'lost event connection fails the active stream and forbids reuse',
    () async {
      final stream = await player.start(pcm());
      connection.controller.addError(
        const AudioException('backendDisconnected', 'engine detached'),
      );
      expect((await stream.done).outcome, AudioOutcome.failed);
      await expectLater(
        player.start(pcm()),
        throwsA(code('backendDisconnected')),
      );
    },
  );

  test('resume acknowledgement preserves a native playing event', () async {
    final stream = await player.start(pcm(paused: true));
    connection.controlGate = Completer<void>();
    final resuming = stream.resume();
    connection.emit(AudioState.playing);
    connection.controlGate!.complete();
    await resuming;
    expect(stream.snapshot.state, AudioState.playing);
  });

  test(
    'Opus uses owned packet batches and rejects the byte entry point',
    () async {
      final stream = await player.start(
        AudioStreamConfig(input: OpusPacketInput(channels: 2)),
      );
      final bytes = Uint8List.fromList([1, 2, 3]);
      connection.writeGate = Completer<void>();
      final writing = stream.writePackets([bytes]);
      bytes[0] = 99;
      expect(connection.packets!.single, [1, 2, 3]);
      connection.writeGate!.complete();
      await writing;
      expect(() => stream.write(Uint8List(1)), throwsA(isA<AudioException>()));
      expect(stream.config.input.toMessage(), {
        'kind': 'opusPackets',
        'channels': 2,
      });
    },
  );

  test('configuration rejects impossible bounds before native allocation', () {
    expect(() => PcmInput(sampleRate: 0, channels: 1), throwsArgumentError);
    expect(() => PcmInput(sampleRate: 24000, channels: 3), throwsArgumentError);
    expect(
      () => AudioBufferLimits(maxWriteBytes: 9, inputCapacityBytes: 8),
      throwsArgumentError,
    );
    expect(
      () => AudioBufferLimits(startupWatermark: const Duration(seconds: 1)),
      throwsArgumentError,
    );
    expect(() => AudioBufferLimits(maxPacketsPerWrite: 0), throwsArgumentError);
    expect(
      () => AacPacketInput(audioSpecificConfig: Uint8List(1)),
      throwsArgumentError,
    );
    expect(() => OpusPacketInput(channels: 0), throwsArgumentError);
    expect(() => OpusPacketInput(channels: 3), throwsArgumentError);
    expect(connection.opened, isEmpty);
  });
}
