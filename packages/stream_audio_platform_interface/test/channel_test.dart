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
      expect(controlCalls.first.arguments, {'protocol': 1, 'nativeData': true});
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
