import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const control = MethodChannel('dev.streamaudio/control');
  const events = MethodChannel('dev.streamaudio/events/7');
  const codec = StandardMethodCodec();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<String> calls;
  late List<MethodCall> controlCalls;
  late bool sendReady;
  Future<void> emit(Object? value) => messenger.handlePlatformMessage(
    events.name,
    codec.encodeSuccessEnvelope(value),
    (_) {},
  );

  setUp(() {
    calls = [];
    controlCalls = [];
    sendReady = true;
    messenger.setMockMethodCallHandler(control, (call) async {
      calls.add(call.method);
      controlCalls.add(call);
      return call.method == 'create' ? 7 : null;
    });
    messenger.setMockMethodCallHandler(events, (call) async {
      calls.add(call.method);
      if (call.method == 'listen' && sendReady) {
        await emit({'type': 'ready', 'playerId': 7});
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(control, null);
    messenger.setMockMethodCallHandler(events, null);
  });

  test(
    'old native ready falls back to EOF without unknown method calls',
    () async {
      final connection = await MethodChannelStreamAudioPlatform().create();
      addTearDown(connection.dispose);
      expect(await (connection as PcmSequenceConnection).markPcm(1), isFalse);
      expect(calls, ['create', 'listen']);
    },
  );

  test(
    'creation rejects invalid metadata and releases only allocated IDs',
    () async {
      final replies = [
        {'playerId': 0, 'dataOwner': 0},
        {'playerId': 8, 'dataOwner': 0},
        {'playerId': 9, 'decoderSlot': 0},
        {'playerId': 10, 'playerSlot': -1},
      ];
      final released = <int>[];
      messenger.setMockMethodCallHandler(control, (call) async {
        if (call.method == 'create') return replies.removeAt(0);
        if (call.method == 'dispose') {
          released.add(call.arguments['playerId'] as int);
        }
        return null;
      });
      for (var remaining = replies.length; remaining > 0; remaining--) {
        await expectLater(
          MethodChannelStreamAudioPlatform().create(),
          throwsA(
            isA<AudioException>().having((e) => e.code, 'code', 'protocol'),
          ),
        );
      }
      expect(released, [8, 9, 10]);
      expect(calls, isEmpty);
    },
  );

  test(
    'invalid decoder slot releases the child without closing its parent',
    () async {
      final parent = await MethodChannelStreamAudioPlatform(
        useNativeData: false,
      ).create();
      addTearDown(parent.dispose);
      final released = <int>[];
      messenger.setMockMethodCallHandler(control, (call) async {
        if (call.method == 'create') return {'playerId': 8, 'decoderSlot': -1};
        if (call.method == 'dispose') {
          released.add(call.arguments['playerId'] as int);
        }
        return null;
      });
      await expectLater(
        (parent as SequenceDecoderFactory).createDecoder((_, _) async {}),
        throwsA(
          isA<AudioException>().having((e) => e.code, 'code', 'protocol'),
        ),
      );
      expect(released, [8]);
      await parent.dispose();
      expect(released, [8, 7]);
    },
  );

  test('普通播放器复用空闲通道，忽略上一实例迟到的事件', () async {
    const slot = MethodChannel('dev.streamaudio/player/0');
    var id = 7;
    final released = <int>[];
    messenger.setMockMethodCallHandler(control, (call) async {
      if (call.method == 'create') {
        expect(call.arguments['reusePlayerEvents'], true);
        return {'playerId': ++id, 'playerSlot': 0};
      }
      if (call.method == 'dispose') {
        released.add(call.arguments['playerId'] as int);
      }
      return null;
    });
    messenger.setMockMethodCallHandler(slot, (call) async {
      if (call.method == 'listen') {
        if (id == 9) {
          await messenger.handlePlatformMessage(
            slot.name,
            codec.encodeSuccessEnvelope({'type': 'snapshot', 'playerId': 8}),
            (_) {},
          );
        }
        await messenger.handlePlatformMessage(
          slot.name,
          codec.encodeSuccessEnvelope({
            'type': 'ready',
            'playerId': id,
            'pcmMarkers': true,
          }),
          (_) {},
        );
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(slot, null));
    final platform = MethodChannelStreamAudioPlatform(useNativeData: false);
    for (var i = 0; i < 2; i++) {
      final player = await platform.create();
      await player.dispose();
    }
    expect(released, [8, 9]);
  });

  group('decoded block acknowledgements', () {
    const slot = MethodChannel('dev.streamaudio/decoder/0');
    late SequenceDecoderFactory factory;
    late int id;
    late List<int> accepted;
    Future<void> send(Map<String, Object> value) =>
        messenger.handlePlatformMessage(
          slot.name,
          codec.encodeSuccessEnvelope(value),
          (_) {},
        );
    Future<void> block(int generation, int length, {int? player}) => send({
      'type': 'decoded',
      'playerId': player ?? id,
      'generation': generation,
      'rate': 24000,
      'channels': 1,
      'length': length,
    });
    final config = AudioStreamConfig(input: const Mp3Input());
    setUp(() async {
      final parent = await MethodChannelStreamAudioPlatform(
        useNativeData: false,
      ).create();
      addTearDown(parent.dispose);
      factory = parent as SequenceDecoderFactory;
      id = 7;
      accepted = [];
      messenger.setMockMethodCallHandler(control, (call) async {
        if (call.method == 'acceptDecoded') {
          accepted.add(call.arguments['generation'] as int);
        }
        if (call.method != 'create') return null;
        expect(call.arguments['reuseDecoderEvents'], true);
        return {'playerId': ++id, 'decoderSlot': 0};
      });
      messenger.setMockMethodCallHandler(slot, (call) async {
        if (call.method == 'listen') {
          await send({'type': 'ready', 'playerId': id});
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(slot, null));
    });

    test('a recycled decoder channel ignores the previous player', () async {
      final lengths = <int>[];
      Future<void> receive(PcmInput format, int length) async =>
          lengths.add(length);
      final first = await factory.createDecoder(receive);
      await first.dispose();
      final second = await factory.createDecoder(receive);
      addTearDown(second.dispose);
      await second.open(1, config);
      await block(1, 4, player: 8);
      await block(1, 8);
      await Future<void>.delayed(Duration.zero);
      expect(lengths, [8]);
      expect(accepted, [1]);
    });

    test(
      'stop invalidates pending acceptance and old generation events',
      () async {
        final gate = Completer<void>();
        final lengths = <int>[];
        final decoder = await factory.createDecoder((_, length) async {
          lengths.add(length);
          if (length == 4) await gate.future;
        });
        addTearDown(decoder.dispose);
        await decoder.open(1, config);
        await block(1, 4);
        await decoder.stop(1);
        await decoder.open(2, config);
        await block(1, 6);
        await block(2, 8);
        gate.complete();
        await Future<void>.delayed(Duration.zero);
        expect(lengths, [4, 8]);
        expect(accepted, [2]);
      },
    );

    test('next block may arrive before acceptDecoded returns', () async {
      final lengths = <int>[];
      final decoder = await factory.createDecoder((_, length) async {
        lengths.add(length);
      });
      addTearDown(decoder.dispose);
      await decoder.open(1, config);
      messenger.setMockMethodCallHandler(control, (call) async {
        if (call.method == 'acceptDecoded') {
          accepted.add(call.arguments['generation'] as int);
          if (accepted.length == 1) await block(1, 8);
        }
        return null;
      });
      await block(1, 4);
      await Future<void>.delayed(Duration.zero);
      expect(lengths, [4, 8]);
      expect(accepted, [1, 1]);
    });

    test('terminal invalidates an outstanding block before disposal', () async {
      final gate = Completer<void>();
      final lengths = <int>[];
      final decoder = await factory.createDecoder((_, length) async {
        lengths.add(length);
        await gate.future;
      });
      addTearDown(decoder.dispose);
      await decoder.open(1, config);
      final terminal = decoder.events.first;
      await block(1, 4);
      await send({
        'type': 'snapshot',
        'playerId': id,
        'generation': 1,
        'state': 'failed',
        'errorCode': 'malformedInput',
        'errorMessage': 'bad tail',
        'positionUs': 0,
        'bufferedUs': 0,
      });
      await block(1, 8);
      gate.complete();
      expect((await terminal).error?.code, 'malformedInput');
      await Future<void>.delayed(Duration.zero);
      expect(lengths, [4]);
      expect(accepted, isEmpty);
    });

    test('overlapping blocks fail before a second output write', () async {
      final gate = Completer<void>();
      final lengths = <int>[];
      final decoder = await factory.createDecoder((_, length) async {
        lengths.add(length);
        await gate.future;
      });
      addTearDown(decoder.dispose);
      final errors = <Object>[];
      final sub = decoder.events.listen((_) {}, onError: errors.add);
      addTearDown(sub.cancel);
      await decoder.open(1, config);
      await block(1, 4);
      await block(1, 8);
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(lengths, [4]);
      expect(
        errors.single,
        isA<AudioException>().having((e) => e.code, 'code', 'protocol'),
      );
      expect(accepted, isEmpty);
    });
  });

  test(
    'third PCM slot needs markers and an explicit integer capacity',
    () async {
      sendReady = false;
      for (final (markers, capacity, enabled) in [
        (false, 3, false),
        (true, null, false),
        (true, 3.0, false),
        (true, 2, false),
        (true, 3, true),
      ]) {
        final pending = MethodChannelStreamAudioPlatform().create();
        await Future<void>.delayed(Duration.zero);
        await emit({
          'type': 'ready',
          'playerId': 7,
          'pcmMarkers': markers,
          'maxPendingPcmBoundaries': ?capacity,
        });
        final connection = await pending;
        try {
          // 迟到的重复握手不能改变已经生效的准入限制。
          await emit({
            'type': 'ready',
            'playerId': 7,
            'pcmMarkers': true,
            'maxPendingPcmBoundaries': enabled ? 2 : 3,
          });
          expect(
            connection is PcmBoundaryCapacity &&
                (connection as PcmBoundaryCapacity).maxPendingPcmBoundaries >=
                    3,
            enabled,
          );
        } finally {
          await connection.dispose();
        }
      }
    },
  );

  test('PCM markers and a frozen cursor use the selected generation', () async {
    sendReady = false;
    final pending = MethodChannelStreamAudioPlatform().create();
    await Future<void>.delayed(Duration.zero);
    await emit({'type': 'ready', 'playerId': 7, 'pcmMarkers': true});
    final connection = await pending;
    addTearDown(connection.dispose);
    final pcm = connection as PcmSequenceConnection;
    messenger.setMockMethodCallHandler(control, (call) async {
      if (call.method == 'dispose') return null;
      expect(call.arguments, {'playerId': 7, 'generation': 3});
      return call.method == 'freezePcm' ? 12345 : false;
    });
    expect(await pcm.markPcm(3), isFalse);
    expect(await pcm.freezePcm(3), 12345);
  });
  test(
    'create waits for event readiness and cancel precedes native disposal',
    () async {
      sendReady = false;
      var created = false;
      final future = MethodChannelStreamAudioPlatform().create().then((c) {
        created = true;
        return c;
      });
      await Future<void>.delayed(Duration.zero);
      expect(created, isFalse);
      await emit({'type': 'ready', 'playerId': 7});
      final connection = await future;
      await connection.dispose();
      await connection.dispose();
      expect(calls, ['create', 'listen', 'cancel', 'dispose']);
      expect(controlCalls.first.arguments, {
        'protocol': 1,
        'nativeData': true,
        'reusePlayerEvents': true,
      });
    },
  );

  test(
    'codec preserves packet boundaries, IDs, generation and configuration',
    () async {
      final connection = await MethodChannelStreamAudioPlatform().create();
      expect(connection.copiesInputSynchronously, false);
      await connection.open(
        3,
        AudioStreamConfig(
          input: AacPacketInput(
            audioSpecificConfig: Uint8List.fromList([0x12, 0x10]),
          ),
        ),
      );
      await connection.writePackets(3, [
        Uint8List.fromList([1]),
        Uint8List.fromList([2, 3]),
      ]);
      final open = controlCalls[1].arguments as Map;
      expect(open['playerId'], 7);
      expect(open['generation'], 3);
      expect(open['config']['input']['asc'], [0x12, 0x10]);
      expect(controlCalls[2].arguments['packets'], [
        [1],
        [2, 3],
      ]);
      await connection.dispose();
    },
  );

  test(
    'malformed failure becomes a protocol error instead of an uncaught cast',
    () async {
      final connection = await MethodChannelStreamAudioPlatform().create();
      final failure = expectLater(
        connection.events,
        emitsError(
          isA<AudioException>().having((e) => e.code, 'code', 'protocol'),
        ),
      );
      await emit({
        'type': 'snapshot',
        'playerId': 7,
        'generation': 1,
        'state': 'failed',
        'positionUs': 0,
        'bufferedUs': 0,
      });
      await failure;
      await connection.dispose();
    },
  );

  test('valid failure retains native error code and generation', () async {
    final connection = await MethodChannelStreamAudioPlatform().create();
    final event = connection.events.first;
    await emit({
      'type': 'snapshot',
      'playerId': 7,
      'generation': 9,
      'state': 'failed',
      'positionUs': 4,
      'bufferedUs': 0,
      'errorCode': 'truncatedInput',
      'errorMessage': 'partial frame',
    });
    final result = await event;
    expect(result.generation, 9);
    expect(result.error?.code, 'truncatedInput');
    expect(result.position.inMicroseconds, 4);
    await connection.dispose();
  });

  test('native method failures normalize to AudioException', () async {
    final connection = await MethodChannelStreamAudioPlatform().create();
    messenger.setMockMethodCallHandler(control, (call) async {
      if (call.method == 'open') {
        throw PlatformException(code: 'unsupportedFormat', message: 'not yet');
      }
      return null;
    });
    await expectLater(
      connection.open(1, AudioStreamConfig(input: const Mp3Input())),
      throwsA(
        isA<AudioException>().having(
          (e) => e.code,
          'code',
          'unsupportedFormat',
        ),
      ),
    );
    await connection.dispose();
  });
  test('missing ready times out and releases the allocated ID', () async {
    sendReady = false;
    await expectLater(
      MethodChannelStreamAudioPlatform().create(),
      throwsA(
        isA<AudioException>().having(
          (e) => e.code,
          'code',
          'backendDisconnected',
        ),
      ),
    );
    expect(calls, ['create', 'listen', 'cancel', 'dispose']);
  });

  test('unknown event types are rejected even with valid counters', () async {
    final connection = await MethodChannelStreamAudioPlatform().create();
    final failure = expectLater(
      connection.events,
      emitsError(
        isA<AudioException>().having((e) => e.code, 'code', 'protocol'),
      ),
    );
    await emit({
      'type': 'unexpected',
      'playerId': 7,
      'generation': 1,
      'state': 'playing',
      'positionUs': 0,
      'bufferedUs': 0,
    });
    await failure;
    await connection.dispose();
  });
}
