import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dev.streamaudio/control');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  Map<String, Object> response() => {
    'version': 1,
    'platform': 'android',
    'osVersion': '16 (API 36)',
    'inputs': ['pcm', 'mp3', 'adts', 'aacPackets'],
    'systemDecoders': ['mp3', 'aac', 'opus'],
    'softwareDecoders': ['opus'],
  };
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'queries without player allocation; OS Opus is not plugin Opus',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return response();
      });
      final caps = await MethodChannelStreamAudioPlatform().capabilities();
      expect(calls.map((c) => c.method), ['capabilities']);
      expect(calls.single.arguments, {'protocol': 1});
      expect(caps.systemDecoders, contains('opus'));
      expect(caps.inputs, isNot(contains('opus')));
      expect(caps.inputs, contains('aacPackets'));
      expect(caps.softwareDecoders, contains('opus'));
      expect(() => caps.softwareDecoders.clear(), throwsUnsupportedError);
      expect(() => caps.inputs.add('opus'), throwsUnsupportedError);
      expect(() => caps.systemDecoders.clear(), throwsUnsupportedError);
    },
  );

  test('capability sets own their data and preserve future identifiers', () {
    final data = response();
    (data['inputs'] as List<String>).add('futureInput');
    final caps = AudioCapabilities.fromMessage(data);
    (data['inputs'] as List<String>).clear();
    expect(caps.inputs, contains('futureInput'));
  });

  test(
    'malformed or incompatible capability replies fail explicitly',
    () async {
      for (final value in [
        null,
        [],
        {},
        {...response(), 'version': 2},
        {...response(), 'platform': ''},
        {...response(), 'osVersion': 123},
        {
          ...response(),
          'inputs': ['pcm', null],
        },
        {...response(), 'systemDecoders': 'aac'},
      ]) {
        messenger.setMockMethodCallHandler(channel, (call) async => value);
        await expectLater(
          MethodChannelStreamAudioPlatform().capabilities(),
          throwsA(
            isA<AudioException>().having((e) => e.code, 'code', 'protocol'),
          ),
        );
      }
    },
  );

  test('enumeration failure is not an empty supported-format list', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(
        code: 'nativeFailure',
        message: 'enumeration failed',
      );
    });
    await expectLater(
      MethodChannelStreamAudioPlatform().capabilities(),
      throwsA(
        isA<AudioException>().having((e) => e.code, 'code', 'nativeFailure'),
      ),
    );
  });
}
