import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';
import 'package:stream_audio_platform_interface/src/native_data.dart';

Map<String, Object> distribution(List<int> times) {
  times.sort();
  return {
    'count': times.length,
    'p50Us': times[times.length ~/ 2],
    'p95Us': times[(times.length * .95).floor()],
    'p99Us': times[(times.length * .99).floor()],
  };
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('bounded payload preparation and native admission comparison', (
    _,
  ) async {
    expect(kProfileMode, isTrue, reason: 'Run with flutter drive --profile');
    final saved = StreamAudioPlatform.instance;
    const codec = StandardMethodCodec();
    const control = MethodChannel('dev.streamaudio/control');
    final ownerReply = (await control.invokeMapMethod('create', {
      'protocol': 1,
      'nativeData': true,
    }))!;
    final data = NativeAudioData(ownerReply['dataOwner'] as int);
    final results = <Map<String, Object>>[];
    try {
      // Payload preparation only: Dart ownership + encoding, versus FFI copy +
      // ticket encoding. Neither branch includes native decoding/queue admission.
      for (final size in [17, 512, 8192, 65536, 1048576]) {
        final input = Uint8List(size);
        for (var round = 0; round < 4; round++) {
          for (final native in round.isEven ? [false, true] : [true, false]) {
            final times = <int>[];
            var encodedBytes = 0;
            for (var i = 0; i < (size == 1048576 ? 100 : 500); i++) {
              final clock = Stopwatch()..start();
              int? token;
              final Map<String, Object> args;
              if (native) {
                token = data.publish([input]);
                args = {'playerId': 1, 'generation': 1, 'token': token};
              } else {
                args = {
                  'playerId': 1,
                  'generation': 1,
                  'bytes': Uint8List.fromList(input),
                };
              }
              encodedBytes = codec
                  .encodeMethodCall(
                    MethodCall(native ? 'writeNative' : 'write', args),
                  )
                  .lengthInBytes;
              times.add(clock.elapsedMicroseconds);
              if (token != null) data.drop(token);
            }
            results.add({
              'scope': 'dartPreparation',
              'native': native,
              'size': size,
              'round': round,
              'encodedBytes': encodedBytes,
              ...distribution(times),
            });
          }
        }
      }
      // Paused PCM below capacity isolates write acknowledgement from rendering
      // and backpressure. This is admission latency, not playback CPU/latency.
      for (final size in [512, 8192]) {
        for (var round = -1; round < 4; round++) {
          for (final native in round.isEven ? [false, true] : [true, false]) {
            StreamAudioPlatform.instance = MethodChannelStreamAudioPlatform(
              useNativeData: native,
            );
            final player = await StreamAudioPlayer.create();
            try {
              final stream = await player.start(
                AudioStreamConfig(
                  input: PcmInput(sampleRate: 24000, channels: 1),
                  startPaused: true,
                  buffers: AudioBufferLimits(
                    maxWriteBytes: 8192,
                    inputCapacityBytes: 1048576,
                  ),
                ),
              );
              final input = Uint8List(size);
              final times = <int>[];
              for (var i = 0; i < 64; i++) {
                final clock = Stopwatch()..start();
                await stream.write(input).timeout(const Duration(seconds: 5));
                times.add(clock.elapsedMicroseconds);
              }
              await stream.stop();
              if (round >= 0) {
                results.add({
                  'scope': 'nativeAdmission',
                  'native': native,
                  'size': size,
                  'round': round,
                  ...distribution(times),
                });
              }
            } finally {
              await player.dispose();
            }
          }
        }
      }
    } finally {
      StreamAudioPlatform.instance = saved;
      await control.invokeMethod<void>('dispose', {
        'playerId': ownerReply['playerId'],
      });
    }
    final report = {
      'platform': Platform.operatingSystem,
      'os': Platform.operatingSystemVersion,
      'mode': 'profile',
      'results': results,
    };
    binding.reportData = report;
    // ignore: avoid_print
    print('M8_BENCHMARK ${jsonEncode(report)}');
  });
}
