import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'support/player_test_support.dart';

class _Decoder extends FakeConnection implements SequenceDecoder {
  _Decoder(this.receive);
  final DecodedBlock receive;
  Completer<void>? disposeGate;
  @override
  Future<void> dispose() async {
    if (disposeGate case final gate?) await gate.future;
    await super.dispose();
  }

  final submissions = <(int, int, int)>[];
  @override
  Future<void> submit(int outputGeneration, int offset, int length) async {
    submissions.add((outputGeneration, offset, length));
    await writeGate?.future;
  }
}

class _Device extends FakeConnection
    implements SequenceDecoderFactory, PcmBoundaryCapacity {
  @override
  int maxPendingPcmBoundaries = 3;
  @override
  bool get supportsDecoding => true;
  final decoders = <_Decoder>[];
  Completer<void>? createGate, decoderOpenGate;
  @override
  Future<SequenceDecoder> createDecoder(DecodedBlock receive) async {
    final decoder = _Decoder(receive)..openGate = decoderOpenGate;
    decoders.add(decoder);
    await createGate?.future;
    return decoder;
  }

  bool rejectStop = false;
  @override
  Future<void> stop(int generation) {
    if (rejectStop) throw const AudioException('nativeFailure', 'stop');
    return super.stop(generation);
  }

  final startedPaused = <bool>[];
  @override
  Future<void> open(int generation, AudioStreamConfig config) {
    startedPaused.add(config.startPaused);
    return super.open(generation, config);
  }

  final writes = <List<int>>[];
  int cursor = 0;
  @override
  Future<void> write(int generation, Uint8List bytes) async {
    writes.add(bytes.toList());
    await super.write(generation, bytes);
  }

  Completer<bool>? markGate;
  @override
  Future<bool> markPcm(int generation) async {
    commands.add('mark');
    return markGate?.future ?? true;
  }

  Completer<int>? freezeGate;
  @override
  Future<int> freezePcm(int generation) async {
    commands.add('freeze');
    return freezeGate?.future ?? cursor;
  }

  void advance(int frames, {int rate = 24000}) {
    cursor = frames;
    controller.add(
      AudioPlatformEvent(
        generation: opened.last,
        state: AudioState.playing,
        position: Duration(microseconds: frames * 1000000 ~/ rate),
      ),
    );
  }
}

class _Platform extends StreamAudioPlatform {
  final device = _Device();
  @override
  Future<AudioConnection> create() async => device;
}

void main() {
  final original = StreamAudioPlatform.instance;
  late AudioSequence sequence;
  late _Device device;
  final mono = PcmInput(sampleRate: 24000, channels: 1);
  setUp(() async {
    final platform = _Platform();
    StreamAudioPlatform.instance = platform;
    device = platform.device;
    sequence = await AudioSequence.create();
  });
  tearDown(() async {
    await sequence.dispose();
    StreamAudioPlatform.instance = original;
  });
  void requestInput(int bytes) {
    device.controller.add(
      AudioPlatformEvent(
        generation: device.opened.last,
        state: AudioState.playing,
        pcmInputNeededAtBytes: bytes,
      ),
    );
  }

  test(
    'lookahead before mark acknowledgement drains without advancing playback',
    () async {
      final item = await sequence.openStream(mono);
      await item.write(Uint8List(4));
      final gate = device.markGate = Completer<bool>();
      final sealing = item.endInput();
      await tick();
      requestInput(4);
      await tick();
      expect(device.commands, isNot(contains('endInput')));
      gate.complete(true);
      await sealing;
      await tick();
      expect(device.commands.where((s) => s == 'endInput'), hasLength(1));
      expect(item.snapshot!.position, Duration.zero);
      expect(sequence.currentStream, same(item));
      device.emit(AudioState.completed);
      expect((await item.done).outcome, AudioOutcome.completed);
    },
  );

  test('decoder drains on mark when lookahead arrived first', () async {
    final item = await sequence.openStream(const Mp3Input());
    final decoder = device.decoders.single;
    await decoder.receive(mono, 4);
    await item.endInput();
    await tick();
    final gate = device.markGate = Completer<bool>();
    decoder.emit(AudioState.completed);
    await tick();
    requestInput(4);
    await tick();
    expect(device.commands, ['mark']);
    gate.complete(true);
    // 编码输入确认后已经让出过一轮，段界确认后不再多等定时器。
    await tick();
    expect(device.commands, ['mark', 'endInput']);
    expect(item.snapshot!.position, Duration.zero);
    device.emit(AudioState.completed);
    expect((await item.done).outcome, AudioOutcome.completed);
  });

  test('late decoder lookahead drains without another event turn', () async {
    final item = await sequence.openStream(const Mp3Input());
    final decoder = device.decoders.single;
    await decoder.receive(mono, 4);
    await item.endInput();
    await tick();
    decoder.emit(AudioState.completed);
    await tick();
    expect(device.commands, ['mark']);
    requestInput(4);
    requestInput(4);
    await tick();
    expect(device.commands, ['mark', 'endInput']);
    expect(item.snapshot!.position, Duration.zero);
    device.emit(AudioState.completed);
    expect((await item.done).outcome, AudioOutcome.completed);
  });

  for (final early in [false, true]) {
    test(
      'decoder lookahead preserves a waiting successor (early=$early)',
      () async {
        final first = await sequence.openStream(const Mp3Input());
        final decoder = device.decoders.single;
        await decoder.receive(mono, 4);
        await first.endInput();
        final second = await sequence.openStream(const AdtsInput());
        if (early) device.markGate = Completer<bool>();
        decoder.emit(AudioState.completed);
        await tick();
        requestInput(4);
        await tick();
        if (early) {
          device.markGate!.complete(true);
          device.markGate = null;
          await tick();
        }
        expect(device.commands, ['mark']);
        await device.decoders.last.receive(mono, 2);
        expect(device.opened, [1]);
        expect(device.decoders.last.submissions, [(1, 0, 2)]);
        await second.endInput();
        device.decoders.last.emit(AudioState.completed);
        await tick();
        requestInput(6);
        await tick();
        expect(device.commands, ['mark', 'mark', 'endInput']);
        device.emit(AudioState.completed);
        expect((await first.done).outcome, AudioOutcome.completed);
        expect((await second.done).outcome, AudioOutcome.completed);
      },
    );
  }

  test(
    'lookahead ignores stale boundaries and waits for a sealed successor',
    () async {
      final first = await sequence.openStream(mono);
      await first.write(Uint8List(4));
      await first.endInput();
      final next = await sequence.openStream(mono);
      requestInput(4);
      await tick();
      expect(device.commands, isNot(contains('endInput')));
      await next.write(Uint8List(6));
      await next.endInput();
      requestInput(4);
      await tick();
      expect(device.commands, isNot(contains('endInput')));
      requestInput(10);
      await tick();
      await tick();
      expect(device.commands.where((s) => s == 'endInput'), hasLength(1));
      expect(sequence.currentStream, same(first));
      device.emit(AudioState.completed);
      expect((await first.done).outcome, AudioOutcome.completed);
      expect((await next.done).outcome, AudioOutcome.completed);
    },
  );

  test(
    'failed output event subscription releases the new connection',
    () async {
      final rejected = _Platform();
      StreamAudioPlatform.instance = rejected;
      const failure = AudioException(
        'backendDisconnected',
        'events unavailable',
      );
      rejected.device.eventError = failure;
      await expectLater(AudioSequence.create(), throwsA(same(failure)));
      expect(rejected.device.commands, ['dispose']);
      expect(rejected.device.controller.isClosed, isTrue);
    },
  );

  test(
    'failed decoder event subscription retains capacity until released',
    () async {
      final release = Completer<void>();
      try {
        for (var i = 0; i < 2; i++) {
          final gate = device.createGate = Completer<void>();
          final opening = sequence.openStream(const Mp3Input());
          device.decoders.last
            ..eventError = const AudioException('nativeFailure', 'events')
            ..disposeGate = release;
          gate.complete();
          await expectLater(opening, throwsA(code('nativeFailure')));
          expect(sequence.currentStream, isNull);
        }
        final next = sequence.openStream(const AdtsInput());
        await tick();
        expect(device.decoders, hasLength(2));
        release.complete();
        final stream = await next;
        for (final decoder in device.decoders.take(2)) {
          expect(decoder.commands, ['dispose']);
          expect(decoder.opened, isEmpty);
        }
        expect(device.controller.isClosed, isFalse);
        await stream.stop();
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  test(
    'disconnected output rejects opens before allocating a decoder',
    () async {
      await device.controller.close();
      for (final input in <ByteAudioInput>[const Mp3Input(), mono]) {
        await expectLater(
          sequence.openStream(input),
          throwsA(code('backendDisconnected')),
        );
        expect(sequence.currentStream, isNull);
      }
      expect(device.decoders, isEmpty);
      expect(device.opened, isEmpty);
    },
  );

  test(
    'output disconnect before first PCM releases both decoders and waiter',
    () async {
      final first = await sequence.openStream(const Mp3Input());
      await first.endInput();
      final second = await sequence.openStream(const AdtsInput());
      await second.endInput();
      final waiting = sequence.openStream(mono);
      final rejected = expectLater(
        waiting,
        throwsA(code('backendDisconnected')),
      );
      await device.controller.close();
      await tick();
      expect(sequence.currentStream, isNull);
      await rejected;
      for (final stream in [first, second]) {
        final result = await stream.done;
        expect(result.outcome, AudioOutcome.failed);
        expect(result.error, code('backendDisconnected'));
      }
      expect(device.decoders, hasLength(2));
      for (final decoder in device.decoders) {
        expect(decoder.commands, ['endInput', 'dispose']);
      }
    },
  );

  for (final creating in [true, false]) {
    test(
      'output loss during decoder ${creating ? "creation" : "open"} preserves the cause',
      () async {
        final gate = Completer<void>();
        if (creating) {
          device.createGate = gate;
        } else {
          device.decoderOpenGate = gate;
        }
        final opening = sequence.openStream(const Mp3Input());
        final rejected = expectLater(
          opening,
          throwsA(code('backendDisconnected')),
        );
        await tick();
        expect(device.decoders.single.opened, creating ? isEmpty : [1]);
        await device.controller.close();
        gate.complete();
        await rejected;
        expect(sequence.currentStream, isNull);
        expect(device.decoders.single.commands, ['dispose']);
      },
    );
  }

  for (final creating in [true, false]) {
    test(
      'cancel during decoder ${creating ? "creation" : "open"} wakes producer',
      () async {
        final gate = Completer<void>();
        if (creating) {
          device.createGate = gate;
        } else {
          device.decoderOpenGate = gate;
        }
        Object? error;
        final pending = sequence
            .openStream(const Mp3Input())
            .then<void>(
              (_) {},
              onError: (Object e) {
                error = e;
              },
            );
        try {
          await tick();
          expect(device.decoders.single.opened, creating ? isEmpty : [1]);
          sequence.cancelPendingOpen();
          await tick();
          expect(error, code('cancelled'));
          expect(sequence.currentStream, isNull);
          final next = await sequence.openStream(mono);
          await next.write(Uint8List(2));
          expect(sequence.currentStream, next);
        } finally {
          gate.complete();
          await pending;
        }
        await tick();
        expect(device.decoders.single.commands, ['dispose']);
        expect(device.decoders.single.opened, creating ? isEmpty : [1]);
      },
    );
  }

  test(
    'both dispose callers await late decoder creation and release',
    () async {
      final create = device.createGate = Completer<void>();
      final opening = expectLater(
        sequence.openStream(const Mp3Input()),
        throwsA(code('cancelled')),
      );
      final lateDecoder = device.decoders.single;
      final release = lateDecoder.disposeGate = Completer<void>();
      var finished = 0;
      final closing = [
        for (var i = 0; i < 2; i++) sequence.dispose().then((_) => finished++),
      ];
      try {
        await tick();
        expect(finished, 0);
        create.complete();
        await tick();
        expect(finished, 0);
        expect(device.commands, isEmpty);
      } finally {
        if (!create.isCompleted) create.complete();
        release.complete();
        await opening;
        await Future.wait(closing);
      }
      expect(lateDecoder.opened, isEmpty);
      expect(lateDecoder.commands, ['dispose']);
      expect(device.commands, ['dispose']);
    },
  );

  test(
    'slow disposal bounds decoder allocation until a slot is released',
    () async {
      final release = Completer<void>();
      try {
        for (var i = 0; i < 2; i++) {
          final item = await sequence.openStream(const Mp3Input());
          device.decoders.last.disposeGate = release;
          await item.stop();
        }
        final third = sequence.openStream(const AdtsInput());
        await tick();
        expect(device.decoders, hasLength(2));
        release.complete();
        await third;
        expect(device.decoders, hasLength(3));
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  test(
    'disconnect wakes decoder capacity waiter with no live requests',
    () async {
      final release = Completer<void>();
      try {
        for (var i = 0; i < 2; i++) {
          final item = await sequence.openStream(const Mp3Input());
          device.decoders.last.disposeGate = release;
          await item.stop();
        }
        final third = sequence.openStream(const AdtsInput());
        final rejected = expectLater(
          third,
          throwsA(code('backendDisconnected')),
        );
        await device.controller.close();
        await rejected;
        expect(device.decoders, hasLength(2));
      } finally {
        release.complete();
      }
    },
  );

  test(
    'late factory error frees capacity without replacing cancellation',
    () async {
      final create = device.createGate = Completer<void>();
      final opening = expectLater(
        sequence.openStream(const Mp3Input()),
        throwsA(code('cancelled')),
      );
      sequence.cancelPendingOpen();
      device.createGate = null;
      create.completeError(const AudioException('nativeFailure', 'late'));
      await opening;
      final first = await sequence.openStream(const Mp3Input());
      await first.endInput();
      await sequence.openStream(const AdtsInput());
      expect(device.decoders, hasLength(3));
    },
  );

  Future<SequenceStream> add(List<int> bytes, {PcmInput? input}) async {
    final s = await sequence.openStream(input ?? mono);
    await s.write(Uint8List.fromList(bytes));
    await s.endInput();
    return s;
  }

  group('decoder prefetch after raw PCM', () {
    setUp(() async {
      await sequence.dispose();
      final platform = _Platform();
      StreamAudioPlatform.instance = platform;
      device = platform.device;
      sequence = await AudioSequence.create(prefetchDecoderAfterPcm: true);
    });

    test('matching block joins but a fourth request stays blocked', () async {
      await add([1, 2]);
      await add([3, 4]);
      final third = await sequence.openStream(const OggOpusInput());
      final decoder = device.decoders.single;
      await decoder.receive(mono, 2);
      expect(decoder.submissions, [(1, 0, 2)]);
      await third.endInput();
      decoder.emit(AudioState.completed);
      await tick();
      final fourth = sequence.openStream(const Mp3Input());
      await tick();
      expect(device.decoders, hasLength(1));
      expect(device.commands, ['mark', 'mark', 'mark']);
      sequence.cancelPendingOpen();
      await expectLater(fourth, throwsA(code('cancelled')));
      device.advance(3);
      await tick();
      // 同一进度跨过多个段界后，队列会留一轮接入后继，再发送 EOF。
      await tick();
      expect(device.commands, ['mark', 'mark', 'mark', 'endInput']);
      device.emit(AudioState.completed);
      expect((await third.done).outcome, AudioOutcome.completed);
    });

    test('stopping before first block drains only the original pair', () async {
      final first = await add([1, 2]);
      final second = await add([3, 4]);
      final third = await sequence.openStream(const AdtsInput());
      requestInput(4);
      await tick();
      await third.stop();
      expect((await third.done).outcome, AudioOutcome.stopped);
      expect(device.commands, ['mark', 'mark', 'endInput']);
      device.emit(AudioState.completed);
      expect((await first.done).outcome, AudioOutcome.completed);
      expect((await second.done).outcome, AudioOutcome.completed);
      expect(device.decoders.single.submissions, isEmpty);
    });

    test('different format waits for both PCM streams to finish', () async {
      await add([1, 2]);
      final second = await add([3, 4]);
      await sequence.openStream(const Mp3Input());
      final decoder = device.decoders.single;
      final block = decoder.receive(
        PcmInput(sampleRate: 16000, channels: 1),
        2,
      );
      requestInput(4);
      await tick();
      expect(decoder.submissions, isEmpty);
      expect(device.commands, ['mark', 'mark', 'endInput']);
      device.emit(AudioState.completed);
      expect((await second.done).outcome, AudioOutcome.completed);
      await block;
      expect(decoder.submissions, [(2, 0, 2)]);
    });

    test(
      'removing middle PCM replays only retained PCM and decoded bytes',
      () async {
        final first = await add([1, 2, 3, 4]);
        final middle = await add([5, 6]);
        final third = await sequence.openStream(const OggOpusInput());
        final decoder = device.decoders.single;
        await decoder.receive(mono, 4);
        await third.endInput();
        decoder.emit(AudioState.completed);
        await tick();
        device.cursor = 1;
        await middle.stop();
        await tick();
        expect((await middle.done).outcome, AudioOutcome.stopped);
        expect(device.writes, [
          [1, 2, 3, 4],
          [5, 6],
          [3, 4],
        ]);
        expect(decoder.submissions, [(1, 0, 4), (2, 0, 4)]);
        device.advance(3);
        await tick();
        await tick();
        expect(device.commands.last, 'endInput');
        device.emit(AudioState.completed);
        expect((await first.done).outcome, AudioOutcome.completed);
        expect((await third.done).outcome, AudioOutcome.completed);
      },
    );

    test('empty third decoder waits for both preceding boundaries', () async {
      final first = await add([1, 2]);
      final second = await add([3, 4]);
      final empty = await sequence.openStream(const AdtsInput());
      await empty.endInput();
      device.decoders.single.emit(AudioState.completed);
      await tick();
      device.advance(1);
      expect((await first.done).outcome, AudioOutcome.completed);
      await tick();
      expect(empty.snapshot, isNull);
      expect(sequence.currentStream, second);
      requestInput(4);
      await tick();
      expect(device.commands.last, 'endInput');
      device.emit(AudioState.completed);
      expect((await second.done).outcome, AudioOutcome.completed);
      expect((await empty.done).outcome, AudioOutcome.completed);
      expect(device.opened, [1]);
    });

    test('two boundary slots still require first completion', () async {
      device.maxPendingPcmBoundaries = 2;
      await add([1, 2]);
      await add([3, 4]);
      final third = sequence.openStream(const OggOpusInput());
      await tick();
      expect(device.decoders, isEmpty);
      device.advance(1);
      await third;
      expect(device.decoders, hasLength(1));
    });
  });

  group('adaptive raw PCM', () {
    test('targets 60 ms beyond the head and refills after crossing', () async {
      device.maxPendingPcmBoundaries = 6;
      final first = await add(Uint8List(576));
      await add(Uint8List(576));
      expect(sequence.canPrefetchPcm(mono), isTrue);
      expect(
        sequence.canPrefetchPcm(PcmInput(sampleRate: 16000, channels: 1)),
        isFalse,
      );
      await add(Uint8List(2304));
      expect(sequence.canPrefetchPcm(mono), isFalse);
      final pending = add(Uint8List(576));
      await tick();
      expect(device.writes, hasLength(3));
      device.advance(288);
      await first.done;
      await pending;
      expect(device.writes, hasLength(4));
    });
    test(
      'long head, fixed limits and pauses suppress speculative synthesis',
      () async {
        await add(Uint8List(4800));
        await add([1, 2]);
        expect(sequence.canPrefetchPcm(mono), isFalse);
        device.advance(2400);
        await tick();
        await add([3, 4]);
        expect(sequence.canPrefetchPcm(mono), isTrue);
        await sequence.pause();
        expect(sequence.canPrefetchPcm(mono), isFalse);
        await sequence.resume();
        expect(sequence.canPrefetchPcm(mono), isTrue);
      },
    );
    test('explicit false and a limited device keep two slots', () async {
      for (final explicit in [false, true]) {
        await sequence.dispose();
        final platform = _Platform();
        StreamAudioPlatform.instance = platform;
        device = platform.device..maxPendingPcmBoundaries = explicit ? 6 : 2;
        sequence = await AudioSequence.create(
          prefetchThirdPcm: explicit ? false : null,
        );
        await add([1, 2]);
        await add([3, 4]);
        expect(sequence.canPrefetchPcm(mono), isFalse);
        final pending = sequence.openStream(mono);
        await tick();
        sequence.cancelPendingOpen();
        await expectLater(pending, throwsA(code('cancelled')));
      }
    });

    test('explicit double buffering retains the old gate', () async {
      await sequence.dispose();
      final platform = _Platform();
      StreamAudioPlatform.instance = platform;
      device = platform.device;
      sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(maxPcmSegments: 2),
      );
      await add([1, 2]);
      await add([3, 4]);
      expect(sequence.canPrefetchPcm(mono), isFalse);
      final pending = add([5, 6]);
      await tick();
      expect(device.writes, hasLength(2));
      sequence.cancelPendingOpen();
      await expectLater(pending, throwsA(code('cancelled')));
    });
  });

  group('bounded short PCM lookahead', () {
    Future<void> configure(int capacity) async {
      await sequence.dispose();
      final platform = _Platform();
      StreamAudioPlatform.instance = platform;
      device = platform.device..maxPendingPcmBoundaries = capacity;
      sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(maxPcmSegments: 6),
      );
    }

    for (final capacity in [2, 3, 6, 9]) {
      test(
        'admission is bounded by both peers at capacity $capacity',
        () async {
          await configure(capacity);
          final count = capacity.clamp(2, 6);
          final items = <SequenceStream>[];
          for (var i = 0; i < count; i++) {
            items.add(await add([i, 0]));
          }
          final pending = add([99, 0]);
          await tick();
          expect(device.writes, hasLength(count));
          device.advance(count - 1);
          await pending;
          for (final item in items.take(count - 1)) {
            expect((await item.done).outcome, AudioOutcome.completed);
          }
          expect(sequence.currentStream, items.last);
          expect(device.writes.last, [99, 0]);
        },
      );
    }

    test(
      'several stops share a freeze and replay only remaining PCM',
      () async {
        await configure(6);
        final items = <SequenceStream>[];
        for (var i = 0; i < 6; i++) {
          items.add(await add([i, 0, i, 1]));
        }
        final gate = device.freezeGate = Completer<int>();
        final stops = [
          for (final i in [1, 3, 4]) items[i].stop(),
        ];
        await tick();
        expect(device.commands.where((c) => c == 'freeze'), hasLength(1));
        gate.complete(1);
        await Future.wait(stops);
        await tick();
        expect(device.writes.skip(6), [
          [0, 1],
          [2, 0, 2, 1],
          [5, 0, 5, 1],
        ]);
        for (final i in [1, 3, 4]) {
          expect((await items[i].done).outcome, AudioOutcome.stopped);
        }
      },
    );
  });

  group('opt-in third PCM stream', () {
    Future<void> openSequence([AudioBufferLimits? buffers]) async {
      await sequence.dispose();
      final platform = _Platform();
      StreamAudioPlatform.instance = platform;
      device = platform.device;
      sequence = await AudioSequence.create(
        prefetchThirdPcm: true,
        buffers: buffers ?? AudioBufferLimits(),
      );
    }

    setUp(() => openSequence());

    test(
      'route loss on reopen rejects all retained streams from that freeze',
      () async {
        final first = await add([1, 2, 3, 4]);
        final second = await add([5, 6]);
        final third = await add([7, 8]);
        device.cursor = 1;
        device.openError = const AudioException(
          'routeChanged',
          'Replaced sink',
        );
        await third.stop();
        expect((await third.done).outcome, AudioOutcome.stopped);
        expect((await first.done).error?.code, 'routeChanged');
        expect((await second.done).error?.code, 'routeChanged');
        expect(device.opened, hasLength(2));
        expect(device.writes, hasLength(3));
        device.openError = null;
        final fresh = await add([9, 10]);
        expect(device.writes.last, [9, 10]);
        await fresh.stop();
      },
    );

    for (final reason in [
      'nativeFailure',
      'mediaServicesReset',
      'cancelled',
      'audioInterrupted',
    ]) {
      test(
        'failed recovery cannot replay the next retained stream: $reason',
        () async {
          final first = await add([1, 2, 3, 4]);
          final second = await add([5, 6]);
          final third = await add([7, 8]);
          device.cursor = 1;
          final gate = Completer<void>();
          final opening = reason == 'nativeFailure';
          if (opening) {
            device.openGate = gate;
          } else {
            device.writeGate = gate;
          }
          await third.stop();
          await tick();
          expect(device.opened, [1, 2]);
          device.openGate = device.writeGate = null;
          final error = AudioException(reason, 'output unavailable');
          if (opening) {
            gate.completeError(error);
          } else {
            device.emit(AudioState.failed, error: error);
            gate.complete();
          }
          await tick();
          expect(device.opened, [1, 2]);
          expect((await third.done).outcome, AudioOutcome.stopped);
          expect((await first.done).error, same(error));
          expect((await second.done).error, same(error));
          expect(
            device.writes.skip(3),
            opening
                ? isEmpty
                : equals([
                    [3, 4],
                  ]),
          );
          final fresh = await add([9, 10]);
          expect(device.opened, [1, 2, 3]);
          expect(device.writes.last, [9, 10]);
          await fresh.stop();
        },
      );
    }

    test(
      'stopping during recovery keeps the other survivor playable',
      () async {
        final first = await add([1, 2, 3, 4]);
        final second = await add([5, 6]);
        final third = await add([7, 8]);
        final gate = device.openGate = Completer<void>();
        await third.stop();
        await tick();
        expect(device.opened, [1, 2]);
        device.openGate = null;
        await first.stop();
        gate.complete();
        await tick();
        expect(device.opened, [1, 2, 3]);
        expect(device.writes.skip(3), [
          [5, 6],
        ]);
        expect((await first.done).outcome, AudioOutcome.stopped);
        device.advance(1);
        await tick();
        device.emit(AudioState.completed);
        expect((await second.done).outcome, AudioOutcome.completed);
      },
    );

    test('only matching raw PCM can use the third slot', () async {
      final a = await add([1, 2]);
      final b = await add([3, 4]);
      final c = await add([5, 6]);
      expect(device.writes, hasLength(3));
      final fourth = add([7, 8]);
      await tick();
      expect(device.writes, hasLength(3));
      device.advance(1);
      expect((await a.done).outcome, AudioOutcome.completed);
      final d = await fourth;
      expect(device.writes, hasLength(4));
      device.advance(3);
      await tick();
      expect((await b.done).outcome, AudioOutcome.completed);
      expect((await c.done).outcome, AudioOutcome.completed);
      expect(sequence.currentStream, d);
    });

    for (final mode in ['capacity', 'format', 'decoder']) {
      test('retain two slots for $mode', () async {
        if (mode == 'capacity') device.maxPendingPcmBoundaries = 2;
        await add([1, 2]);
        await add([3, 4]);
        final pending = sequence.openStream(switch (mode) {
          'format' => PcmInput(sampleRate: 16000, channels: 1),
          'decoder' => const Mp3Input(),
          _ => mono,
        });
        await tick();
        expect(device.decoders, isEmpty);
        sequence.cancelPendingOpen();
        await expectLater(pending, throwsA(code('cancelled')));
        expect(device.writes, hasLength(2));
      });
    }

    for (final index in [0, 1, 2]) {
      test('stop stream $index replays both survivors in order', () async {
        final items = [
          await add([1, 2, 3, 4]),
          await add([5, 6, 7, 8]),
          await add([9, 10, 11, 12]),
        ];
        device.cursor = 1;
        await items[index].stop();
        await tick();
        expect((await items[index].done).outcome, AudioOutcome.stopped);
        expect(device.opened, [1, 2]);
        expect(device.writes.skip(3), [
          if (index != 0) [3, 4],
          if (index != 1) [5, 6, 7, 8],
          if (index != 2) [9, 10, 11, 12],
        ]);
      });
    }

    test('queued fourth waits for both replacement boundaries', () async {
      await add([1, 2, 3, 4]);
      final b = await add([5, 6]);
      await add([7, 8]);
      final fourth = add([9, 10]);
      final gate = device.freezeGate = Completer<int>();
      final stop = b.stop();
      await tick();
      expect(device.writes, hasLength(3));
      gate.complete(1);
      await stop;
      await fourth;
      expect(device.writes.skip(3), [
        [3, 4],
        [7, 8],
        [9, 10],
      ]);
      expect(device.opened, [1, 2]);
    });

    test('invalid cursor fails both survivors without replay', () async {
      final a = await add([1, 2]);
      final b = await add([3, 4]);
      final c = await add([5, 6]);
      device.cursor = 4;
      await expectLater(b.stop(), throwsA(code('protocol')));
      expect((await a.done).error, code('protocol'));
      expect((await b.done).outcome, AudioOutcome.stopped);
      expect((await c.done).error, code('protocol'));
      expect(device.opened, [1]);
      expect(device.writes, hasLength(3));
    });

    test(
      'clear interrupts a shared freeze and cancels queued admission',
      () async {
        final a = await add([1, 2]);
        final b = await add([3, 4]);
        final c = await add([5, 6]);
        final gate = device.freezeGate = Completer<int>();
        final pending = expectLater(
          sequence.openStream(mono),
          throwsA(code('cancelled')),
        );
        final stops = Future.wait([a.stop(), b.stop()]);
        await tick();
        await sequence.stop();
        await pending;
        await stops;
        for (final item in [a, b, c]) {
          expect((await item.done).outcome, AudioOutcome.stopped);
        }
        gate.complete(0);
        await tick();
        expect(device.opened, [1]);
        expect(device.writes, hasLength(3));
      },
    );

    test('a write during freeze follows both retained segments', () async {
      await add([1, 2, 3, 4]);
      final b = await add([5, 6]);
      final c = await sequence.openStream(mono);
      await c.write(Uint8List.fromList([7, 8]));
      final gate = device.freezeGate = Completer<int>();
      final stop = b.stop();
      final write = c.write(Uint8List.fromList([9, 10]));
      await tick();
      expect(device.writes, hasLength(3));
      gate.complete(1);
      await stop;
      await write;
      await c.endInput();
      expect(device.writes.skip(3).expand((b) => b), [3, 4, 7, 8, 9, 10]);
    });

    test('a frozen cursor in the third skips both consumed prefixes', () async {
      final a = await add([1, 2]);
      final b = await add([3, 4]);
      await add([5, 6, 7, 8]);
      device.cursor = 3;
      await b.stop();
      await tick();
      expect((await a.done).outcome, AudioOutcome.completed);
      expect((await b.done).outcome, AudioOutcome.stopped);
      expect(device.writes.skip(3), [
        [7, 8],
      ]);
    });

    test('two withdrawals preserve a split frame in the open tail', () async {
      final a = await add([1, 2, 3, 4]);
      final b = await add([5, 6, 7, 8]);
      final c = await sequence.openStream(mono);
      await c.write(Uint8List.fromList([9, 10, 11]));

      device.cursor = 2;
      await a.stop();
      await tick();
      expect(device.writes.skip(3).expand((data) => data), [
        5,
        6,
        7,
        8,
        9,
        10,
        11,
      ]);

      // 第二次冻结时只剩半帧，下一次写入才能补齐它。
      final beforeReplay = device.writes.length;
      device.cursor = 3;
      await b.stop();
      await tick();
      expect(c.snapshot!.position.inMicroseconds, 41);
      await c.write(Uint8List.fromList([12, 13, 14]));
      await c.endInput();
      expect(device.writes.skip(beforeReplay).expand((data) => data), [
        11,
        12,
        13,
        14,
      ]);
      device.advance(2);
      await tick();
      device.emit(AudioState.completed);
      expect((await c.done).outcome, AudioOutcome.completed);
      expect(c.snapshot!.position.inMicroseconds, 125);
    });

    test(
      'second withdrawal during replay retains pending PCM in order',
      () async {
        await openSequence(AudioBufferLimits(maxWriteBytes: 4));
        final a = await add([1, 2]);
        final b = await add([3, 4, 5, 6]);
        final c = await sequence.openStream(mono);
        await c.write(Uint8List.fromList([7, 8, 9, 10]));
        await c.write(Uint8List.fromList([11, 12, 13, 14]));

        // 第一代已播放到 b 中间，第二代只保留 b 的最后一帧。
        device.cursor = 2;
        final mark = device.markGate = Completer<bool>();
        await a.stop();
        await tick();
        expect(device.writes.last, [5, 6]);
        final old = device.writeGate = Completer<void>();
        device.markGate = null;
        mark.complete(true);
        await tick();
        expect(device.writes.last, [7, 8, 9, 10]);
        var accepted = false;
        final pending = c
            .write(Uint8List.fromList([15, 16]))
            .then((_) => accepted = true);

        // 第二代播完 b 和 c 的首帧。旧回执不能提前放行 c 的新写入。
        final beforeReplay = device.writes.length;
        final current = device.writeGate = Completer<void>();
        device.cursor = 2;
        await b.stop();
        await tick();
        expect(device.opened, [1, 2, 3]);
        expect(device.writes.last, [9, 10, 11, 12]);
        old.complete();
        await tick();
        expect(accepted, isFalse);
        device.writeGate = null;
        current.complete();
        await pending;
        await c.endInput();
        expect(
          device.writes.skip(beforeReplay).expand((data) => data),
          List.generate(8, (i) => 9 + i),
        );
        expect((await a.done).outcome, AudioOutcome.stopped);
        expect((await b.done).outcome, AudioOutcome.stopped);
        device.advance(4);
        await tick();
        device.emit(AudioState.completed);
        expect((await c.done).outcome, AudioOutcome.completed);
        expect(c.snapshot!.position.inMicroseconds, 208);
        expect(b.snapshot!.position.inMicroseconds, 83);
      },
    );

    test('invalid shared cursor fails only the remaining stream', () async {
      final a = await add([1, 2, 3, 4]);
      final b = await add([5, 6]);
      final c = await add([7, 8]);
      final next = add([9, 10]);
      device.advance(1);
      await tick();
      final gate = device.freezeGate = Completer<int>();
      final first = expectLater(b.stop(), throwsA(code('protocol')));
      final second = a.stop();
      gate.complete(0);
      await first;
      await second;
      expect((await a.done).outcome, AudioOutcome.stopped);
      expect(a.snapshot!.position.inMicroseconds, 41);
      expect((await b.done).outcome, AudioOutcome.stopped);
      expect((await c.done).error, code('protocol'));
      expect(device.commands.where((e) => e == 'freeze'), hasLength(1));
      final d = await next;
      expect(device.opened, [1, 2]);
      expect(device.writes.skip(3), [
        [9, 10],
      ]);
      await d.stop();
    });

    test('rejected freeze preserves a concurrent truncated input', () async {
      final a = await add([1, 2]);
      final b = await add([3, 4]);
      final c = await sequence.openStream(mono);
      await c.write(Uint8List.fromList([5]));
      final gate = device.freezeGate = Completer<int>();
      final stopping = expectLater(a.stop(), throwsA(code('nativeFailure')));
      final closing = expectLater(
        c.endInput(),
        throwsA(code('truncatedInput')),
      );
      gate.completeError(const AudioException('nativeFailure', 'no cursor'));
      await Future.wait([stopping, closing]);
      expect((await a.done).outcome, AudioOutcome.stopped);
      expect((await b.done).error, code('nativeFailure'));
      expect((await c.done).error, code('truncatedInput'));
      expect(device.opened, [1]);
    });

    test(
      'route failure overrides both withdrawals before cursor reply',
      () async {
        final a = await add([1, 2]);
        final b = await add([3, 4]);
        final c = await add([5, 6]);
        final gate = device.freezeGate = Completer<int>();
        final stops = Future.wait([a.stop(), c.stop()]);
        device.emit(
          AudioState.failed,
          error: const AudioException('routeChanged', 'lost'),
        );
        await stops;
        for (final item in [a, b, c]) {
          expect((await item.done).error, code('routeChanged'));
        }
        gate.complete(0);
        await tick();
        expect(device.opened, [1]);
        expect(device.writes, hasLength(3));
      },
    );

    test('two stops during one freeze preserve only the last stream', () async {
      final a = await add([1, 2]);
      final b = await add([3, 4]);
      final c = await add([5, 6]);
      final gate = device.freezeGate = Completer<int>();
      final stops = Future.wait([a.stop(), b.stop()]);
      await tick();
      gate.complete(0);
      await stops;
      await tick();
      expect(device.commands.where((e) => e == 'freeze'), hasLength(1));
      expect(sequence.currentStream, c);
      expect(device.writes.skip(3), [
        [5, 6],
      ]);
    });
  });

  test(
    'stream submitted while clearing an empty sequence is scheduled',
    () async {
      final clearing = sequence.stop();
      final opening = sequence.openStream(mono);
      await clearing;
      final item = await opening;
      await tick();
      expect(device.opened, [1]);
      await item.write(Uint8List(2));
    },
  );

  test(
    'synchronous stop rejection cannot split shared stop outcomes',
    () async {
      final first = await add([1, 2, 3, 4]);
      final second = await add([5, 6]);
      device.advance(1);
      await tick();
      device.rejectStop = true;
      await expectLater(sequence.stop(), throwsA(code('nativeFailure')));
      expect((await first.done).outcome, AudioOutcome.stopped);
      expect((await second.done).outcome, AudioOutcome.stopped);
      expect(first.snapshot!.position.inMicroseconds, 41);
      expect(second.snapshot!.position, Duration.zero);
      expect(sequence.needsRecreation, isTrue);
      expect(device.commands, isNot(contains('freeze')));
    },
  );

  test(
    'overlapping clears keep decoder admission closed until native stop',
    () async {
      await add([1, 2]);
      final gate = device.stopGate = Completer<void>();
      try {
        final first = sequence.stop();
        final again = sequence.stop();
        final pending = sequence.openStream(const Mp3Input());
        await tick();
        expect(device.decoders, isEmpty);
        gate.complete();
        await Future.wait([first, again]);
        await pending;
        expect(device.decoders, hasLength(1));
        expect(device.commands.where((e) => e == 'stop'), hasLength(1));
      } finally {
        if (!gate.isCompleted) gate.complete();
      }
    },
  );

  test(
    'same format crosses three boundaries without EOF or clock drift',
    () async {
      final a = await add([1, 2, 3, 4]);
      final b = await add([5, 6, 7, 8]);
      expect(device.opened, [1]);
      expect(device.commands, ['mark', 'mark']);
      expect(b.snapshot, isNull);
      device.advance(3);
      expect((await a.done).outcome, AudioOutcome.completed);
      expect(a.snapshot!.position.inMicroseconds, 83);
      expect(b.snapshot!.position.inMicroseconds, 41);
      final c = await add([9, 10]);
      device.advance(5);
      expect((await b.done).outcome, AudioOutcome.completed);
      // 两段一起跨过时，从前段完成通知起只让出一轮。
      await tick();
      expect(b.snapshot!.position.inMicroseconds, 83);
      expect(device.opened, [1]);
      expect(device.writes.expand((x) => x), List.generate(10, (i) => i + 1));
      expect(device.commands, ['mark', 'mark', 'mark', 'endInput']);
      expect(sequence.currentStream, c);
      device.emit(AudioState.completed);
      expect((await c.done).outcome, AudioOutcome.completed);
      expect(c.snapshot!.position.inMicroseconds, 41);
    },
  );
  test(
    'render before mark leaves the producer a turn to open the next PCM',
    () async {
      final a = await sequence.openStream(mono);
      await a.write(Uint8List.fromList([1, 2]));
      device.advance(1);
      await tick();
      await a.endInput();
      final b = await add([3, 4]);
      expect(device.commands, ['mark', 'mark']);
      expect((await a.done).outcome, AudioOutcome.completed);
      device.advance(2);
      await tick();
      device.emit(AudioState.completed);
      expect((await b.done).outcome, AudioOutcome.completed);
    },
  );

  test(
    'two boundaries in one event preserve a waiting third request',
    () async {
      final a = await add([1, 2]);
      final b = await add([3, 4]);
      final pending = add([5, 6]);
      device.advance(2);
      final c = await pending;
      expect((await a.done).outcome, AudioOutcome.completed);
      expect((await b.done).outcome, AudioOutcome.completed);
      expect(device.opened, [1]);
      expect(device.commands, ['mark', 'mark', 'mark']);
      device.advance(3);
      await tick();
      device.emit(AudioState.completed);
      expect((await c.done).outcome, AudioOutcome.completed);
    },
  );

  test(
    'back-to-back boundaries allow joining after the final snapshot',
    () async {
      final first = await add([1, 2]);
      final second = await add([3, 4]);
      // 适配层通过异步事件流转发完成通知，后一个段末可能先于订阅回调到达。
      final completed = first.snapshots.last;
      device.advance(1);
      device.advance(2);
      expect((await completed).state, AudioState.completed);
      expect(device.commands, ['mark', 'mark']);
      final third = await add([5, 6]);
      expect((await second.done).outcome, AudioOutcome.completed);
      expect(device.commands, ['mark', 'mark', 'mark']);
      expect(device.opened, [1]);
      device.advance(3);
      await tick();
      device.emit(AudioState.completed);
      expect((await third.done).outcome, AudioOutcome.completed);
    },
  );

  test('repeated tail events drain once when the handoff is unused', () async {
    final first = await add([1, 2]);
    final second = await add([3, 4]);
    final completed = first.snapshots.last;
    device.advance(1);
    device.advance(2);
    device.advance(2);
    await completed;
    expect(device.commands, ['mark', 'mark']);
    await tick();
    expect(device.commands, ['mark', 'mark', 'endInput']);
    device.emit(AudioState.completed);
    expect((await second.done).outcome, AudioOutcome.completed);
  });

  test(
    'producer collecting the first of two crossed boundaries can still join',
    () async {
      final first = await add([1, 2]);
      final second = await add([3, 4]);
      device.advance(2);
      // 与长播入口一样，先回收最早的句柄，再申请下一个。
      Future<void> collect() async {
        final result = await first.done.timeout(const Duration(seconds: 5));
        expect(result.outcome, AudioOutcome.completed);
      }

      await collect();
      final third = await sequence.openStream(const Mp3Input());
      await third.endInput();
      await tick();
      expect(device.commands, ['mark', 'mark']);
      final decoder = device.decoders.single;
      await decoder.receive(mono, 2);
      expect((await second.done).outcome, AudioOutcome.completed);
      expect(decoder.submissions, [(1, 0, 2)]);
      decoder.emit(AudioState.completed);
      await tick();
      device.advance(3);
      await tick();
      device.emit(AudioState.completed);
      expect((await third.done).outcome, AudioOutcome.completed);
      expect(device.opened, [1]);
    },
  );

  for (final cancel in [false, true]) {
    test(
      'lookahead while third waits for first boundary, cancel=$cancel',
      () async {
        final first = await add([1, 2]);
        final second = await add([3, 4, 5, 6]);
        final pending = sequence.openStream(const AdtsInput());
        requestInput(6);
        await tick();
        expect(device.commands, ['mark', 'mark']);
        device.advance(1);
        expect((await first.done).outcome, AudioOutcome.completed);
        final third = await pending;
        await tick();
        expect(device.commands, ['mark', 'mark']);
        if (cancel) {
          await third.stop();
          expect((await third.done).outcome, AudioOutcome.stopped);
          expect(device.commands, ['mark', 'mark', 'endInput']);
        } else {
          final decoder = device.decoders.single;
          await decoder.receive(mono, 2);
          expect(decoder.submissions, [(1, 0, 2)]);
          await third.endInput();
          decoder.emit(AudioState.completed);
          await tick();
          device.advance(4);
          await tick();
          await tick();
          expect(device.commands, ['mark', 'mark', 'mark', 'endInput']);
        }
        device.emit(AudioState.completed);
        expect((await second.done).outcome, AudioOutcome.completed);
        if (!cancel) expect((await third.done).outcome, AudioOutcome.completed);
        expect(device.opened, [1]);
      },
    );
  }

  test('third slot cannot hold two filter-only segments forever', () async {
    final first = await add([1, 2]);
    final second = await add([3, 4]);
    final pending = sequence.openStream(const Mp3Input());
    // 两段合计不足转换器的前瞻，设备无法先归还第一段来释放名额。
    requestInput(4);
    await tick();
    expect(device.commands, ['mark', 'mark']);
    await Future<void>.delayed(sequence.buffers.resumeWatermark);
    expect(device.commands, ['mark', 'mark', 'endInput']);
    device.emit(AudioState.completed);
    expect((await first.done).outcome, AudioOutcome.completed);
    expect((await second.done).outcome, AudioOutcome.completed);
    final third = await pending;
    await device.decoders.single.receive(mono, 2);
    expect(device.decoders.single.submissions, [(2, 0, 2)]);
    await third.stop();
  });

  test('cancelling a decoder slot waiter releases the rendered tail', () async {
    final release = Completer<void>();
    try {
      for (var i = 0; i < 2; i++) {
        final item = await sequence.openStream(const Mp3Input());
        device.decoders.last.disposeGate = release;
        await item.stop();
      }
      final head = await add([1, 2]);
      final cancelled = expectLater(
        sequence.openStream(const AdtsInput()),
        throwsA(code('cancelled')),
      );
      device.advance(1);
      await tick();
      expect(device.commands, ['mark']);
      sequence.cancelPendingOpen();
      await cancelled;
      await tick();
      expect(device.commands, ['mark', 'endInput']);
      device.emit(AudioState.completed);
      expect((await head.done).outcome, AudioOutcome.completed);
    } finally {
      release.complete();
    }
  });

  test('pending decoder can join after the last frame rendered', () async {
    final a = await add([1, 2, 3, 4]);
    final b = await sequence.openStream(const AdtsInput());
    await b.endInput();
    device.advance(2);
    await tick();
    expect(device.commands, ['mark']);
    final decoder = device.decoders.single;
    await decoder.receive(mono, 4);
    expect((await a.done).outcome, AudioOutcome.completed);
    expect(decoder.submissions, [(1, 0, 4)]);
    decoder.emit(AudioState.completed);
    await tick();
    device.advance(4);
    await tick();
    expect(device.commands, ['mark', 'mark', 'endInput']);
    device.emit(AudioState.completed);
    expect((await b.done).outcome, AudioOutcome.completed);
  });

  for (final arrives in [true, false]) {
    test(
      'paused handoff keeps expired slot until resume, arrives=$arrives',
      () async {
        final head = await add([1, 2, 3, 4]);
        final next = await sequence.openStream(const Mp3Input());
        final decoder = device.decoders.single;
        requestInput(4);
        await tick();
        await sequence.pause();
        await Future<void>.delayed(sequence.buffers.resumeWatermark);
        expect(device.commands, ['mark', 'pause']);
        if (arrives) {
          await decoder.receive(mono, 2);
          expect(decoder.submissions, [(1, 0, 2)]);
          await next.endInput();
          decoder.emit(AudioState.completed);
          await tick();
        }
        await sequence.resume();
        if (arrives) {
          expect(device.commands, ['mark', 'pause', 'mark', 'resume']);
          device.advance(3);
          await tick();
          await tick();
        } else {
          expect(device.commands, ['mark', 'pause', 'resume', 'endInput']);
          await next.stop();
        }
        expect(device.commands.where((s) => s == 'endInput'), hasLength(1));
        device.emit(AudioState.completed);
        expect((await head.done).outcome, AudioOutcome.completed);
        expect(
          (await next.done).outcome,
          arrives ? AudioOutcome.completed : AudioOutcome.stopped,
        );
        expect(device.opened, [1]);
      },
    );
  }

  test('a stalled successor cannot prevent the head from draining', () async {
    final a = await add([1, 2]);
    final b = await sequence.openStream(const Mp3Input());
    device.advance(1);
    await tick();
    expect(device.commands, ['mark']);
    await Future<void>.delayed(sequence.buffers.resumeWatermark);
    expect(device.commands, ['mark', 'endInput']);
    device.emit(AudioState.completed);
    expect((await a.done).outcome, AudioOutcome.completed);
    await b.stop();
  });

  test(
    'decoder arriving during drain submits once to the next output',
    () async {
      final a = await add([1, 2, 3, 4]);
      final b = await sequence.openStream(const AdtsInput());
      await b.endInput();
      final decoder = device.decoders.single;
      device.advance(2);
      await tick();
      await Future<void>.delayed(sequence.buffers.resumeWatermark);
      expect(device.commands, ['mark', 'endInput']);

      // 旧输出已封口，首块先于旧输出的完成回执到达。
      final first = decoder.receive(mono, 4);
      await tick();
      expect(decoder.submissions, isEmpty);
      expect(device.opened, [1]);
      device.emit(AudioState.completed);
      expect((await a.done).outcome, AudioOutcome.completed);
      await first;
      expect(device.opened, [1, 2]);
      expect(decoder.submissions, [(2, 0, 4)]);
      device.emit(AudioState.completed, generation: 1);
      await tick();
      expect(sequence.currentStream, same(b));

      await decoder.receive(mono, 2);
      decoder.emit(AudioState.completed);
      await tick();
      device.advance(3);
      await tick();
      expect(device.commands, ['mark', 'endInput', 'mark', 'endInput']);
      device.emit(AudioState.completed);
      expect((await b.done).outcome, AudioOutcome.completed);
      expect(decoder.submissions, [(2, 0, 4), (2, 4, 2)]);
      expect(a.snapshot!.position.inMicroseconds, 83);
      expect(b.snapshot!.position.inMicroseconds, 125);
    },
  );

  test('empty successor cannot hold the last device boundary', () async {
    final a = await add([1, 2]);
    final b = await sequence.openStream(const Mp3Input());
    await b.endInput();
    device.advance(1);
    await tick();
    device.decoders.single.emit(AudioState.completed);
    await tick();
    expect(device.commands, ['mark', 'endInput']);
    device.emit(AudioState.completed);
    expect((await a.done).outcome, AudioOutcome.completed);
    expect((await b.done).outcome, AudioOutcome.completed);
  });

  test('later decoder cannot overtake a slow first decoder', () async {
    final a = await sequence.openStream(const Mp3Input());
    await a.endInput();
    final b = await sequence.openStream(const AdtsInput());
    await b.endInput();
    final first = device.decoders.first;
    final second = device.decoders.last;
    final pending = second.receive(mono, 12);
    await tick();
    expect(device.opened, isEmpty);
    await first.receive(mono, 4);
    await first.receive(mono, 6);
    expect(second.submissions, isEmpty);
    first.emit(AudioState.completed);
    await pending;
    expect(first.submissions, [(1, 0, 4), (1, 4, 6)]);
    expect(second.submissions, [(1, 0, 12)]);
    second.emit(AudioState.completed);
    await tick();
    device.advance(11);
    expect((await a.done).outcome, AudioOutcome.completed);
    await tick();
    expect(device.commands.last, 'endInput');
    device.emit(AudioState.completed);
    expect((await b.done).outcome, AudioOutcome.completed);
    expect(device.commands, ['mark', 'mark', 'endInput']);
  });
  test(
    'late decoder error rolls back only unplayed predecessor frames',
    () async {
      final a = await sequence.openStream(const Mp3Input());
      final first = device.decoders.first;
      await first.receive(mono, 20);
      await a.endInput();
      first.emit(AudioState.completed);
      final b = await sequence.openStream(const AdtsInput());
      final second = device.decoders.last;
      await second.receive(mono, 8);
      device.cursor = 4;
      second.emit(
        AudioState.failed,
        error: const AudioException('malformedInput', 'bad tail'),
      );
      expect((await b.done).error?.code, 'malformedInput');
      expect(b.snapshot?.state, AudioState.failed);
      await tick();
      expect(first.submissions, [(1, 0, 20), (2, 8, 12)]);
      device.advance(6);
      await tick();
      device.emit(AudioState.completed);
      expect((await a.done).outcome, AudioOutcome.completed);
      expect(a.snapshot!.position.inMicroseconds, 416);
    },
  );
  test(
    'empty decoder waits for head without opening a phantom output',
    () async {
      final head = await add([1, 2]);
      final empty = await sequence.openStream(const AdtsInput());
      await empty.endInput();
      device.decoders.single.emit(AudioState.completed);
      await tick();
      expect(empty.snapshot, isNull);
      device.advance(1);
      await tick();
      device.emit(AudioState.completed);
      await head.done;
      expect((await empty.done).outcome, AudioOutcome.completed);
      expect(empty.snapshot!.position, Duration.zero);
      expect(device.opened, [1]);
    },
  );
  test('PCM changes drain before a new device is opened', () async {
    final a = await add([1, 2]);
    final b = await add([
      3,
      4,
      5,
      6,
    ], input: PcmInput(sampleRate: 24000, channels: 2));
    device.advance(1);
    await tick();
    expect(device.opened, [1]);
    device.emit(AudioState.completed);
    await a.done;
    await tick();
    expect(device.opened, [1, 2]);
    expect(sequence.currentStream, b);
  });
  for (final startPaused in [false, true]) {
    test(
      'opening control follows latest intent before first write, startPaused=$startPaused',
      () async {
        if (startPaused) await sequence.pause();
        final opening = device.openGate = Completer<void>();
        final first = device.controlGate = Completer<void>();
        final item = await sequence.openStream(mono);
        final writing = item.write(Uint8List.fromList([1, 2]));
        await tick();
        expect(device.startedPaused, [startPaused]);
        await (startPaused ? sequence.resume() : sequence.pause());
        opening.complete();
        await tick();
        expect(device.commands, [startPaused ? 'resume' : 'pause']);
        final second = device.controlGate = Completer<void>();
        try {
          await (startPaused ? sequence.pause() : sequence.resume());
          first.complete();
          await tick();
          expect(
            device.commands,
            startPaused ? ['resume', 'pause'] : ['pause', 'resume'],
          );
          expect(device.writes, isEmpty);
          second.complete();
          await writing;
          expect(device.writes.single, [1, 2]);
          expect(
            item.snapshot!.state,
            startPaused ? AudioState.paused : AudioState.buffering,
          );
        } finally {
          if (!first.isCompleted) first.complete();
          if (!second.isCompleted) second.complete();
          await writing;
        }
      },
    );
  }

  for (final route in [false, true]) {
    test(
      'terminal interrupts opening control without writing, route=$route',
      () async {
        final opening = device.openGate = Completer<void>();
        final ack = device.controlGate = Completer<void>();
        final item = await sequence.openStream(mono);
        final writing = expectLater(
          item.write(Uint8List.fromList([1, 2])),
          throwsA(code(route ? 'routeChanged' : 'cancelled')),
        );
        await sequence.pause();
        opening.complete();
        await tick();
        expect(device.commands, ['pause']);
        if (route) {
          device.emit(
            AudioState.failed,
            error: const AudioException('routeChanged', 'lost'),
          );
        } else {
          await item.stop();
        }
        await writing;
        expect(
          (await item.done).outcome,
          route ? AudioOutcome.failed : AudioOutcome.stopped,
        );
        final next = await sequence.openStream(mono);
        await next.write(Uint8List.fromList([3, 4]));
        ack.completeError(const AudioException('nativeFailure', 'late'));
        await tick();
        expect(device.writes.single, [3, 4]);
        expect(device.startedPaused, [false, false]);
      },
    );
  }

  for (final pauseLast in [true, false]) {
    test(
      'controls during freeze only affect replacement, pauseLast=$pauseLast',
      () async {
        final head = await add([1, 2, 3, 4]);
        final tail = await add([5, 6]);
        if (!pauseLast) await sequence.pause();
        final gate = device.freezeGate = Completer<int>();
        final stopping = tail.stop();
        try {
          expect(device.commands.last, 'freeze');
          if (pauseLast) {
            await sequence.pause();
          } else {
            await sequence.resume();
          }
          expect(device.commands.last, 'freeze');
          gate.complete(1);
          await stopping;
          await tick();
          expect(device.opened, [1, 2]);
          expect(device.writes.last, [3, 4]);
          expect(device.startedPaused, [false, pauseLast]);
          expect(
            head.snapshot!.state,
            pauseLast ? AudioState.paused : AudioState.draining,
          );
          expect(head.snapshot!.position.inMicroseconds, 41);
        } finally {
          if (!gate.isCompleted) gate.complete(1);
          await stopping;
        }
      },
    );
  }

  for (final pause in [true, false]) {
    test('pending control follows retained segment, pause=$pause', () async {
      final head = await add([1, 2]);
      final tail = await add([3, 4]);
      if (!pause) await sequence.pause();
      final reply = device.controlGate = Completer<void>();
      final pending = pause ? sequence.pause() : sequence.resume();
      expect(device.commands.last, pause ? 'pause' : 'resume');
      await expectLater(
        pause ? sequence.resume() : sequence.pause(),
        throwsA(code('busy')),
      );
      device.controlGate = null;
      await Future.wait([pending, (pause ? head : tail).stop()]);
      await tick();
      expect(device.startedPaused, [false, pause]);
      reply.complete();
      await tick();
      expect(
        (pause ? tail : head).snapshot!.state,
        pause ? AudioState.paused : AudioState.draining,
      );
    });
  }

  for (final routeLoss in [true, false]) {
    test(
      'pending pause reports terminal without handoff, routeLoss=$routeLoss',
      () async {
        await add([1, 2]);
        final tail = await add([3, 4]);
        final reply = device.controlGate = Completer<void>();
        final pending = expectLater(
          sequence.pause(),
          throwsA(code(routeLoss ? 'routeChanged' : 'cancelled')),
        );
        if (routeLoss) {
          final gate = device.freezeGate = Completer<int>();
          final stopping = tail.stop();
          device.emit(
            AudioState.failed,
            error: const AudioException('routeChanged', 'lost'),
          );
          await stopping;
          gate.complete(0);
        } else {
          await sequence.stop();
        }
        await pending;
        reply.complete();
        await tick();
        expect(device.opened, [1]);
      },
    );
  }

  for (final sealing in [false, true]) {
    test(
      'route loss reaches pending decoder operation, EOF=$sealing',
      () async {
        final item = await sequence.openStream(const OggOpusInput());
        final decoder = device.decoders.single;
        await decoder.receive(mono, 4);
        final gate = Completer<void>();
        if (sealing) {
          decoder.endGate = gate;
        } else {
          decoder.writeGate = gate;
        }
        const lost = AudioException('routeChanged', 'moved');
        final pending = expectLater(
          sealing ? item.endInput() : item.write(Uint8List(4)),
          throwsA(same(lost)),
        );
        device.emit(AudioState.failed, error: lost);
        expect((await item.done).error, same(lost));
        await pending;
        gate.completeError(const AudioException('inputClosed', 'stale'));
        await tick();
        expect(decoder.commands.last, 'dispose');
      },
    );
  }

  for (final cancel in [false, true]) {
    test('paused route loss with a waiting decoder, cancel=$cancel', () async {
      final release = Completer<void>();
      try {
        // 取消分支保持两个旧解码器仍在销毁，确保旧输出失败后还在等名额。
        if (cancel) {
          for (var i = 0; i < 2; i++) {
            final old = await sequence.openStream(const Mp3Input());
            device.decoders.last.disposeGate = release;
            await old.stop();
          }
        }
        final first = await add([1, 2]);
        final second = await add([3, 4]);
        await sequence.pause();
        final waiting = sequence.openStream(const OggOpusInput());
        const lost = AudioException('routeChanged', 'sink replaced');
        device.emit(AudioState.failed, error: lost);
        for (final stream in [first, second]) {
          expect((await stream.done).error, same(lost));
        }
        if (cancel) {
          final cancelled = expectLater(waiting, throwsA(code('cancelled')));
          sequence.cancelPendingOpen();
          await cancelled;
          final fresh = await add([5, 6]);
          expect(device.startedPaused, [false, false]);
          await fresh.stop();
          return;
        }
        final next = await waiting;
        final decoder = device.decoders.single;
        await decoder.receive(mono, 2);
        expect(decoder.submissions, [(2, 0, 2)]);
        expect(device.startedPaused, [false, true]);
        await sequence.resume();
        expect(device.commands.last, 'resume');
        await next.stop();
      } finally {
        release.complete();
      }
    });
  }

  test('route loss fails a third stream already admitted adaptively', () async {
    final first = await add([1, 2]);
    final second = await add([3, 4]);
    final third = await sequence.openStream(mono);
    final gate = device.freezeGate = Completer<int>();
    final stopping = second.stop();
    device.emit(
      AudioState.failed,
      error: const AudioException('routeChanged', 'lost'),
    );
    for (final item in [first, second, third]) {
      expect((await item.done).error, code('routeChanged'));
    }
    await stopping;
    gate.complete(0);
    final fresh = await add([5, 6]);
    expect(device.opened, [1, 2]);
    await fresh.stop();
  });

  test('route loss releases a pending freeze before the old reply', () async {
    device.maxPendingPcmBoundaries = 2;
    final first = await add([1, 2]);
    final second = await add([3, 4]);
    final waiting = sequence.openStream(mono);
    final gate = device.freezeGate = Completer<int>();
    var stopped = false;
    final stopping = second.stop().then((_) => stopped = true);
    expect(device.commands.last, 'freeze');
    device.emit(
      AudioState.failed,
      error: const AudioException('routeChanged', 'lost'),
    );
    for (final item in [first, second]) {
      expect((await item.done).error, code('routeChanged'));
    }
    final next = await waiting;
    await next.write(Uint8List.fromList([5, 6]));
    await tick();
    expect(stopped, isTrue);
    gate.completeError(const AudioException('inputClosed', 'stale reply'));
    await stopping;
    await next.endInput();
    expect(device.opened, [1, 2]);
    expect(device.writes, [
      [1, 2],
      [3, 4],
      [5, 6],
    ]);
    device.advance(1);
    await tick();
    device.emit(AudioState.completed);
    expect((await next.done).outcome, AudioOutcome.completed);
  });

  test(
    'route failure wins over an undelivered cursor in the same turn',
    () async {
      final first = await add([1, 2]);
      final second = await add([3, 4]);
      final gate = device.freezeGate = Completer<int>();
      final stopping = first.stop();
      gate.complete(0);
      device.emit(
        AudioState.failed,
        error: const AudioException('routeChanged', 'lost'),
      );
      await stopping;
      for (final item in [first, second]) {
        expect((await item.done).error, code('routeChanged'));
      }
      expect(device.opened, [1]);
      expect(sequence.currentStream, isNull);
    },
  );

  test(
    'a live output still reports cursor errors to the stop caller',
    () async {
      final first = await add([1, 2]);
      final second = await add([3, 4]);
      final gate = device.freezeGate = Completer<int>();
      final stopping = expectLater(
        second.stop(),
        throwsA(code('nativeFailure')),
      );
      gate.completeError(const AudioException('nativeFailure', 'no cursor'));
      await stopping;
      expect((await first.done).error, code('nativeFailure'));
      expect((await second.done).outcome, AudioOutcome.stopped);
      expect(device.opened, [1]);
    },
  );

  for (final cursor in [-1, 0, 1 << 62]) {
    test('invalid frozen frame $cursor cannot replay consumed PCM', () async {
      final kept = await add([1, 2, 3, 4]);
      final removed = await add([5, 6]);
      device.advance(1);
      await tick();
      expect(kept.snapshot!.position.inMicroseconds, 41);
      device.cursor = cursor;
      await expectLater(removed.stop(), throwsA(code('protocol')));
      expect((await removed.done).outcome, AudioOutcome.stopped);
      expect((await kept.done).error, code('protocol'));
      expect(kept.snapshot!.position.inMicroseconds, 41);
      expect(device.opened, [1]);
      expect(device.writes, [
        [1, 2, 3, 4],
        [5, 6],
      ]);
      final next = await add([7, 8]);
      expect(device.opened, [1, 2]);
      expect(device.writes.last, [7, 8]);
      await next.stop();
    });
  }

  test('equal frozen frame accepts truncated microseconds', () async {
    final kept = await add([1, 2, 3, 4]);
    final removed = await add([5, 6]);
    device.advance(1);
    await tick();
    await removed.stop();
    await tick();
    expect(device.writes.last, [3, 4]);
    expect(kept.snapshot!.position.inMicroseconds, 41);
    await kept.stop();
  });

  test(
    'freeze crosses into successor before the next progress event',
    () async {
      final a = await add([1, 2, 3, 4]);
      final b = await add([5, 6, 7, 8]);
      final events = b.snapshots.toList();
      device.cursor = 3;
      await b.stop();
      expect((await a.done).outcome, AudioOutcome.completed);
      expect(a.snapshot!.position.inMicroseconds, 83);
      expect((await b.done).outcome, AudioOutcome.stopped);
      expect((await events).last.position.inMicroseconds, 41);
      expect(device.opened, [1]);
    },
  );

  test(
    'freeze advances head before its stop and preserves successor',
    () async {
      final a = await add([1, 2, 3, 4]);
      final b = await add([5, 6, 7, 8]);
      device.cursor = 1;
      await a.stop();
      expect(a.snapshot!.position.inMicroseconds, 41);
      await tick();
      expect(device.writes.last, [5, 6, 7, 8]);
      expect(b.snapshot!.position, Duration.zero);
    },
  );

  test(
    'stop during reopen frees the output before a late open failure',
    () async {
      final head = await add([1, 2, 3, 4]);
      final kept = await add([5, 6]);
      final open = device.openGate = Completer<void>();
      try {
        await head.stop();
        await tick();
        expect(device.opened, [1, 2]);
        device.openGate = null;
        final stop = device.stopGate = Completer<void>();
        var stopped = false;
        final stopping = kept.stop().then((_) => stopped = true);
        final next = await sequence.openStream(mono);
        try {
          await tick();
          expect(device.commands.where((c) => c == 'stop'), hasLength(2));
          expect(stopped, isFalse);
          expect(device.opened, [1, 2]);
        } finally {
          stop.complete();
        }
        await stopping;
        await tick();
        expect(device.opened, [1, 2, 3]);
        await next.write(Uint8List.fromList([7, 8]));
        open.completeError(const AudioException('nativeFailure', 'late open'));
        await tick();
        expect(sequence.currentStream, next);
        expect(device.writes, [
          [1, 2, 3, 4],
          [5, 6],
          [7, 8],
        ]);
      } finally {
        if (!open.isCompleted) open.complete();
      }
    },
  );

  test(
    'failed first PCM open preserves a decoded successor and releases a slot',
    () async {
      final open = device.openGate = Completer<void>();
      final first = await sequence.openStream(const Mp3Input());
      await first.endInput();
      final next = await sequence.openStream(const AdtsInput());
      await next.endInput();
      final waiting = sequence.openStream(mono);
      final head = device.decoders.first;
      final successor = device.decoders.last;
      final rejected = expectLater(
        head.receive(mono, 4),
        throwsA(code('cancelled')),
      );
      final block = successor.receive(mono, 8);
      await tick();
      expect(device.opened, [1]);
      expect(successor.submissions, isEmpty);

      device.openGate = null;
      open.completeError(const AudioException('nativeFailure', 'engine start'));
      await rejected;
      expect((await first.done).error, code('nativeFailure'));
      await block;
      final third = await waiting;
      expect(device.opened, [1, 2]);
      expect(head.submissions, isEmpty);
      expect(successor.submissions, [(2, 0, 8)]);
      device.emit(
        AudioState.failed,
        generation: 1,
        error: const AudioException('routeChanged', 'old engine'),
      );
      successor.emit(AudioState.completed);
      await tick();
      expect(sequence.currentStream, next);
      await third.write(Uint8List.fromList([1, 2]));
      await third.endInput();
      await tick();
      expect(device.writes, [
        [1, 2],
      ]);
      device.advance(5);
      expect((await next.done).outcome, AudioOutcome.completed);
      // 同一游标跨过两段时，等本轮前段完成回调处理后才封口设备。
      await tick();
      expect(device.commands, ['mark', 'mark', 'endInput']);
      device.emit(AudioState.completed);
      expect((await third.done).outcome, AudioOutcome.completed);
      expect(device.opened, [1, 2]);
      expect(successor.submissions, [(2, 0, 8)]);
    },
  );

  test(
    'decoder failure releases an opening output for a waiting PCM stream',
    () async {
      final open = device.openGate = Completer<void>();
      final head = await sequence.openStream(const Mp3Input());
      await head.endInput();
      final decoder = device.decoders.single;
      final rejected = expectLater(
        decoder.receive(mono, 4),
        throwsA(code('cancelled')),
      );
      try {
        await tick();
        expect(device.opened, [1]);
        device.openGate = null;
        final next = await add([3, 4]);
        decoder.emit(
          AudioState.failed,
          error: const AudioException('malformedInput', 'invalid tail'),
        );
        await rejected;
        expect((await head.done).error, code('malformedInput'));
        await tick();
        expect(device.opened, [1, 2]);
        expect(device.writes, [
          [3, 4],
        ]);
        expect(decoder.submissions, isEmpty);
        open.complete();
        await tick();
        expect(sequence.currentStream, next);
      } finally {
        if (!open.isCompleted) open.complete();
      }
    },
  );

  test(
    'stop during reopen preserves progress of a partially played successor',
    () async {
      final head = await add([1, 2, 3, 4]);
      final kept = await add([5, 6, 7, 8, 9, 10]);
      final gate = device.openGate = Completer<void>();
      try {
        device.cursor = 4;
        await head.stop();
        await tick();
        expect(device.opened, [1, 2]);
        expect(kept.snapshot?.position.inMicroseconds, 83);
        await kept.stop();
        expect((await kept.done).outcome, AudioOutcome.stopped);
        expect(kept.snapshot!.position.inMicroseconds, 83);
      } finally {
        gate.complete();
        await tick();
      }
      expect(device.writes, [
        [1, 2, 3, 4],
        [5, 6, 7, 8, 9, 10],
      ]);
      expect(kept.snapshot!.state, AudioState.stopped);
    },
  );

  for (final action in [
    'complete',
    'route loss',
    'stop',
    'last ack route loss',
  ]) {
    test('multi-block replay: $action', () async {
      final stereo = PcmInput(sampleRate: 48000, channels: 2);
      final kept = await sequence.openStream(const AdtsInput());
      await kept.endInput();
      final decoder = device.decoders.single;
      await decoder.receive(stereo, 40960);
      await decoder.receive(stereo, 40960);
      decoder.emit(AudioState.completed);
      await tick();
      final tail = await add([1, 2, 3, 4], input: stereo);
      device.cursor = 1024;
      final gate = decoder.writeGate = Completer<void>();
      await tail.stop();
      await tick();
      expect(decoder.submissions.skip(2), [(2, 4096, 65536)]);
      final last = action == 'last ack route loss' ? Completer<void>() : null;
      decoder.writeGate = last;
      final marks = device.commands.where((c) => c == 'mark');
      final before = marks.length;
      gate.complete();
      if (last != null) {
        await tick();
        expect(decoder.submissions.last, (2, 69632, 12288));
        last.complete();
      }
      if (action == 'route loss' || last != null) {
        device.emit(
          AudioState.failed,
          error: const AudioException('routeChanged', 'lost during replay'),
        );
        expect((await kept.done).error, code('routeChanged'));
      } else if (action == 'stop') {
        await kept.stop();
        expect((await kept.done).outcome, AudioOutcome.stopped);
      } else {
        await tick();
        expect(decoder.submissions.last, (2, 69632, 12288));
        device.advance(19456, rate: 48000);
        await tick();
        device.emit(AudioState.completed);
        expect((await kept.done).outcome, AudioOutcome.completed);
        expect(kept.snapshot!.position.inMicroseconds, 426666);
        return;
      }
      await tick();
      expect(decoder.submissions.skip(2), [
        (2, 4096, 65536),
        if (last != null) (2, 69632, 12288),
      ]);
      expect(marks, hasLength(before));
      expect(kept.snapshot!.position.inMicroseconds, 21333);
    });
  }

  test(
    'second withdrawal retains frozen progress when reopening fails',
    () async {
      final head = await sequence.openStream(const Mp3Input());
      await head.endInput();
      final decoder = device.decoders.single;
      await decoder.receive(mono, 24);
      decoder.emit(AudioState.completed);
      await tick();
      final first = await add([1, 2]);
      device.cursor = 3;
      await first.stop();
      await tick();
      expect(decoder.submissions, [(1, 0, 24), (2, 6, 18)]);
      expect(head.snapshot!.position.inMicroseconds, 125);

      final second = await add([3, 4]);
      device.cursor = 2;
      device.openError = const AudioException('routeChanged', 'output lost');
      await second.stop();
      expect((await head.done).error, code('routeChanged'));
      expect(head.snapshot!.position.inMicroseconds, 208);
      expect(head.snapshot!.buffered, Duration.zero);
      expect(device.opened, [1, 2, 3]);
      expect(decoder.submissions, [(1, 0, 24), (2, 6, 18)]);
    },
  );

  test('stopping queued audio restores only unplayed head frames', () async {
    final a = await add([1, 2, 3, 4, 5, 6]);
    final b = await add([7, 8]);
    device.cursor = 2;
    await b.stop();
    await tick();
    expect(device.writes.last, [5, 6]);
    expect(device.opened, [1, 2]);
    device.advance(1);
    await tick();
    device.emit(AudioState.completed);
    await a.done;
    expect(a.snapshot!.position.inMicroseconds, 125);
  });
  test(
    'pause acknowledgement is synchronous even during logical drain',
    () async {
      final a = await add([1, 2, 3, 4]);
      final b = await add([5, 6, 7, 8]);
      device.advance(1);
      await sequence.pause();
      expect(a.snapshot!.state, AudioState.paused);
      expect(b.snapshot, isNull);
      device.advance(1);
      await tick();
      expect(a.snapshot!.state, AudioState.paused);
      await sequence.resume();
      expect(a.snapshot!.position.inMicroseconds, 41);
    },
  );
  test(
    'withdraw head during staged PCM transfer preserves unsent bytes',
    () async {
      await sequence.dispose();
      final platform = _Platform();
      StreamAudioPlatform.instance = platform;
      device = platform.device;
      sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(maxWriteBytes: 4),
      );
      final head = await sequence.openStream(const Mp3Input());
      await head.endInput();
      final decoder = device.decoders.single;
      await decoder.receive(mono, 4);
      final next = await sequence.openStream(mono);
      await next.write(Uint8List.fromList([1, 2, 3, 4]));
      await next.write(Uint8List.fromList([5, 6, 7, 8]));
      final gate = device.writeGate = Completer<void>();
      decoder.emit(AudioState.completed);
      await tick();
      expect(device.writes, [
        [1, 2, 3, 4],
      ]);
      var accepted = false;
      final pending = next
          .write(Uint8List.fromList([9, 10]))
          .then((_) => accepted = true);
      device.writeGate = null;
      // 两帧 MP3 加一帧后段 PCM 已播放，新输出从字节 3 开始。
      device.cursor = 3;
      await head.stop();
      await tick();
      expect(accepted, isTrue);
      gate.complete();
      await tick();
      expect(device.writes.skip(1).expand((bytes) => bytes), [
        3,
        4,
        5,
        6,
        7,
        8,
        9,
        10,
      ]);
      await pending;
      await next.endInput();
      device.advance(4);
      await tick();
      device.emit(AudioState.completed);
      expect((await next.done).outcome, AudioOutcome.completed);
      expect(next.snapshot!.position.inMicroseconds, 208);
    },
  );

  for (final decoded in [false, true]) {
    test(
      'old write ack during freeze keeps backpressure, decoded=$decoded',
      () async {
        final head = await add([1, 2]);
        final kept = await sequence.openStream(
          decoded ? const Mp3Input() : mono,
        );
        final decoder = decoded ? device.decoders.single : null;
        final sink = decoder ?? device;
        final old = sink.writeGate = Completer<void>();
        Future<void> send(List<int> bytes) =>
            decoder?.receive(mono, bytes.length) ??
            kept.write(Uint8List.fromList(bytes));
        var accepted = false;
        final producer = send([3, 4, 5, 6]).then((_) {
          accepted = true;
          return send([7, 8]);
        });
        await tick();
        final freeze = device.freezeGate = Completer<int>();
        final stopping = head.stop();
        await tick();
        final replacement = sink.writeGate = Completer<void>();
        old.complete();
        await tick();
        final beforeCursor = accepted;
        freeze.complete(2);
        await stopping;
        await tick();
        final beforeReplay = accepted;
        sink.writeGate = null;
        replacement.complete();
        await producer;
        expect(beforeCursor, isFalse, reason: 'cursor still pending');
        expect(beforeReplay, isFalse, reason: 'replacement still writing');
        if (decoder != null) {
          expect(decoder.submissions, [(1, 0, 4), (2, 2, 2), (2, 4, 2)]);
        } else {
          expect(device.writes, [
            [1, 2],
            [3, 4, 5, 6],
            [5, 6],
            [7, 8],
          ]);
        }
        await kept.endInput();
        decoder?.emit(AudioState.completed);
        await tick();
        device.advance(2);
        await tick();
        device.emit(AudioState.completed);
        expect((await kept.done).outcome, AudioOutcome.completed);
        expect(kept.snapshot!.position.inMicroseconds, 125);
      },
    );
  }

  for (final cursor in [2, 3]) {
    test(
      'write after freeze cannot extend the cursor limit: $cursor',
      () async {
        final head = await add([1, 2]);
        final kept = await sequence.openStream(mono);
        await kept.write(Uint8List.fromList([3, 4]));
        final freeze = device.freezeGate = Completer<int>();
        final outcome = cursor == 2 ? completes : throwsA(code('protocol'));
        final stopping = expectLater(head.stop(), outcome);
        await tick();
        final writing = expectLater(
          kept.write(Uint8List.fromList([5, 6])),
          outcome,
        );
        await tick();
        final oldWrites = device.writes.length;
        freeze.complete(cursor);
        await Future.wait([stopping, writing]);
        expect(oldWrites, 2);
        if (cursor == 2) {
          expect(device.opened, [1, 2]);
          expect(device.writes.skip(2), [
            [5, 6],
          ]);
        } else {
          expect(device.opened, [1]);
          expect((await kept.done).error, code('protocol'));
        }
      },
    );
  }

  test(
    'decoded block arriving after freeze is submitted only on replacement',
    () async {
      final head = await add([1, 2]);
      await sequence.openStream(const Mp3Input());
      final decoder = device.decoders.single;
      await decoder.receive(mono, 2);
      final freeze = device.freezeGate = Completer<int>();
      final stopping = head.stop();
      await tick();
      final next = decoder.receive(mono, 4);
      await tick();
      freeze.complete(2);
      await stopping;
      await next;
      expect(decoder.submissions, [(1, 0, 2), (2, 2, 4)]);
    },
  );

  test('seal requested after freeze marks only the new output', () async {
    final head = await add([1, 2]);
    final kept = await sequence.openStream(mono);
    await kept.write(Uint8List.fromList([3, 4]));
    final freeze = device.freezeGate = Completer<int>();
    final stopping = head.stop();
    await tick();
    final pending = kept.endInput();
    await tick();
    final commands = device.commands.toList();
    freeze.complete(1);
    await stopping;
    await pending;
    expect(commands, ['mark', 'freeze']);
    expect(device.opened, [1, 2]);
    expect(device.commands.where((c) => c == 'mark'), hasLength(2));
    expect(device.writes.last, [3, 4]);
  });

  for (final operation in ['write', 'submit', 'seal']) {
    test('freeze failure reaches pending successor $operation', () async {
      final head = await add([1, 2]);
      final decoded = operation == 'submit';
      final kept = await sequence.openStream(decoded ? const Mp3Input() : mono);
      final bytes = Uint8List.fromList([3, 4]);
      final gate = Completer<void>();
      late Future<void> request;
      if (decoded) {
        final decoder = device.decoders.single;
        decoder.writeGate = gate;
        request = decoder.receive(mono, bytes.length);
      } else if (operation == 'seal') {
        await kept.write(bytes);
        device.markGate = Completer<bool>();
        request = kept.endInput();
      } else {
        device.writeGate = gate;
        request = kept.write(bytes);
      }
      const failure = AudioException('nativeFailure', 'freeze rejected');
      final pending = expectLater(request, throwsA(same(failure)));
      await tick();
      final freeze = device.freezeGate = Completer<int>();
      final stopping = expectLater(head.stop(), throwsA(same(failure)));
      await tick();
      freeze.completeError(failure);
      await stopping;
      expect((await kept.done).error, same(failure));
      await pending;
      device.markGate?.complete(true);
      gate.complete();
      await tick();
      expect(device.opened, [1]);
    });
  }

  for (final outcome in ['failed', 'stopped', 'reopened']) {
    test('pending successor seal during head withdrawal: $outcome', () async {
      final head = await add([1, 2]);
      final kept = await sequence.openStream(mono);
      await kept.write(Uint8List.fromList([3, 4]));
      final mark = device.markGate = Completer<bool>();
      final open = device.openGate = Completer<void>();
      const failure = AudioException('nativeFailure', 'replacement rejected');
      final pending = kept.endInput();
      final checked = switch (outcome) {
        'failed' => expectLater(pending, throwsA(same(failure))),
        'stopped' => expectLater(pending, throwsA(code('cancelled'))),
        _ => expectLater(pending, completes),
      };
      try {
        await tick();
        expect(device.commands, ['mark', 'mark']);
        device.markGate = null;
        await head.stop();
        await tick();
        expect(device.opened, [1, 2]);
        device.openGate = null;
        if (outcome == 'failed') {
          open.completeError(failure);
        } else if (outcome == 'stopped') {
          await kept.stop();
        } else {
          open.complete();
        }
        await checked;
        mark.completeError(const AudioException('nativeFailure', 'old mark'));
        await tick();
        if (outcome == 'reopened') {
          expect(device.writes.last, [3, 4]);
          expect(device.commands.where((c) => c == 'mark'), hasLength(3));
          device.advance(1);
          await tick();
          device.emit(AudioState.completed);
          expect((await kept.done).outcome, AudioOutcome.completed);
        } else {
          final result = await kept.done;
          if (outcome == 'failed') {
            expect(result.error, same(failure));
          } else {
            expect(result.outcome, AudioOutcome.stopped);
          }
          await add([5, 6]);
          expect(device.opened, [1, 2, 3]);
          expect(device.writes, [
            [1, 2],
            [3, 4],
            [5, 6],
          ]);
        }
      } finally {
        if (!open.isCompleted) open.complete();
        if (!mark.isCompleted) mark.complete(true);
      }
    });
  }

  for (final consumed in [1, 2]) {
    test(
      'old mark during freeze with $consumed successor frames played',
      () async {
        final head = await add([1, 2]);
        final kept = await sequence.openStream(mono);
        await kept.write(Uint8List.fromList([3, 4, 5, 6]));
        final mark = device.markGate = Completer<bool>();
        var sealed = false;
        final pending = kept.endInput().then((_) => sealed = true);
        await tick();
        final freeze = device.freezeGate = Completer<int>();
        final stopping = head.stop();
        await tick();
        mark.complete(true);
        await tick();
        final early = sealed;
        final replacement = device.markGate = Completer<bool>();
        freeze.complete(1 + consumed);
        await stopping;
        await tick();
        expect(early, isFalse);
        if (consumed == 1) {
          expect(sealed, isFalse);
          expect(device.opened, [1, 2]);
          expect(device.writes.skip(2), [
            [5, 6],
          ]);
          replacement.complete(true);
          await pending;
          device.advance(1);
          await tick();
          device.emit(AudioState.completed);
        } else {
          expect(device.opened, [1]);
          expect(device.writes, hasLength(2));
          await pending;
        }
        expect((await kept.done).outcome, AudioOutcome.completed);
        expect(kept.snapshot!.position.inMicroseconds, 83);
      },
    );
  }

  for (final outcome in ['accepted', 'rejected', 'cancelled']) {
    test('pending seal follows replacement mark: $outcome', () async {
      final head = await add([1, 2]);
      final kept = await sequence.openStream(mono);
      await kept.write(Uint8List.fromList([3, 4]));
      final old = device.markGate = Completer<bool>();
      var settled = false;
      final pending = kept.endInput().whenComplete(() => settled = true);
      const failure = AudioException('nativeFailure', 'replacement mark');
      final checked = switch (outcome) {
        'rejected' => expectLater(pending, throwsA(same(failure))),
        'cancelled' => expectLater(pending, throwsA(code('cancelled'))),
        _ => expectLater(pending, completes),
      };
      await tick();
      final replacement = device.markGate = Completer<bool>();
      try {
        await head.stop();
        old.completeError(const AudioException('nativeFailure', 'old mark'));
        await tick();
        expect(device.opened, [1, 2]);
        expect(device.commands.where((c) => c == 'mark'), hasLength(3));
        expect(device.writes, [
          [1, 2],
          [3, 4],
          [3, 4],
        ]);
        final early = settled;
        device.markGate = null;
        SequenceStream? queued;
        if (outcome == 'cancelled') {
          await kept.stop();
        } else if (outcome == 'rejected') {
          replacement.completeError(failure);
        } else {
          // 新输出已播放这一帧，标记返回后可以立即结算保留段并交给第三段。
          queued = await add([5, 6]);
          device.advance(1);
          await tick();
          replacement.complete(true);
        }
        await checked;
        expect(early, isFalse, reason: 'replacement mark still pending');
        if (outcome == 'accepted') {
          expect((await kept.done).outcome, AudioOutcome.completed);
          await tick();
          expect(sequence.currentStream, same(queued));
          expect(device.opened, [1, 2]);
          expect(device.writes.last, [5, 6]);
        } else {
          final result = await kept.done;
          if (outcome == 'rejected') {
            expect(result.error, same(failure));
          } else {
            expect(result.outcome, AudioOutcome.stopped);
          }
          final next = await add([5, 6]);
          if (!replacement.isCompleted) replacement.complete(false);
          await tick();
          expect(sequence.currentStream, next);
          expect(device.opened, [1, 2, 3]);
          expect(device.writes.last, [5, 6]);
        }
      } finally {
        if (!replacement.isCompleted) replacement.complete(true);
      }
    });
  }

  test(
    'stop head while paused preserves the blocked successor write',
    () async {
      final a = await add([1, 2]);
      await sequence.pause();
      final b = await sequence.openStream(mono);
      final gate = device.writeGate = Completer<void>();
      final pending = b.write(Uint8List.fromList([3, 4]));
      device.writeGate = null;
      await a.stop();
      await pending;
      await b.endInput();
      expect(device.writes.last, [3, 4]);
      expect(
        b.snapshot?.state ?? sequence.currentStream?.snapshot?.state,
        isNot(AudioState.playing),
      );
      await sequence.resume();
      gate.complete();
      expect(device.commands.last, 'resume');
    },
  );
  test(
    'reject partial frame at stream boundary and preserve predecessor',
    () async {
      final a = await add([1, 2]);
      final b = await sequence.openStream(mono);
      final notifications = b.snapshots.toList();
      await b.write(Uint8List(1));
      await expectLater(b.endInput(), throwsA(code('truncatedInput')));
      expect((await b.done).outcome, AudioOutcome.failed);
      expect((await notifications).single.state, AudioState.failed);
      expect(b.snapshot?.error, code('truncatedInput'));
      expect(b.snapshot?.inputClosed, isTrue);
      expect(b.snapshot?.buffered, Duration.zero);
      await tick();
      expect(sequence.currentStream, a);
      expect(device.writes.last, [1, 2]);
    },
  );
  test('stopping active PCM retains the final logical position', () async {
    final a = await sequence.openStream(mono);
    await a.write(Uint8List(960));
    final events = a.snapshots.toList();
    device.advance(240);
    await tick();
    await a.stop();
    expect((await a.done).outcome, AudioOutcome.stopped);
    final snapshots = await events;
    expect(
      snapshots.where((e) => e.state == AudioState.stopped).single,
      a.snapshot,
    );
    expect(a.snapshot?.position, const Duration(milliseconds: 10));
    expect(a.snapshot?.buffered, Duration.zero);
    expect(a.snapshot?.inputClosed, isTrue);
  });

  test('failure cursor crosses a boundary before progress delivery', () async {
    final a = await add([1, 2, 3, 4]);
    final b = await add([5, 6, 7, 8]);
    device.controller.add(
      const AudioPlatformEvent(
        generation: 1,
        state: AudioState.failed,
        position: Duration(microseconds: 125),
        error: AudioException('routeChanged', 'lost'),
      ),
    );
    for (final item in [a, b]) {
      expect((await item.done).error?.code, 'routeChanged');
    }
    expect(a.snapshot!.position.inMicroseconds, 83);
    expect(b.snapshot!.position.inMicroseconds, 41);
  });

  test('device failure terminates both joined requests exactly once', () async {
    final a = await add([1, 2]);
    final b = await add([3, 4]);
    final events = [a.snapshots.toList(), b.snapshots.toList()];
    device.emit(
      AudioState.failed,
      error: const AudioException('routeChanged', 'lost'),
    );
    for (final updates in events) {
      final failure = (await updates)
          .where((s) => s.state == AudioState.failed)
          .single;
      expect(failure.error, code('routeChanged'));
    }
    for (final item in [a, b]) {
      expect((await item.done).error?.code, 'routeChanged');
    }
    expect(sequence.currentStream, isNull);
  });
}
