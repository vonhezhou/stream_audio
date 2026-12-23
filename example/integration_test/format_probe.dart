import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

// 仅诊断已知文件的错误拼接。只取真实解码回调元数据，不打开设备或保留 PCM。
Future<Map<String, Object?>> measure(
  SequenceDecoderFactory factory,
  ByteAudioInput input,
  Uint8List bytes,
  int chunk,
) async {
  int frames = 0;
  PcmInput? format;
  final decoder = await factory.createDecoder((pcm, size) async {
    format ??= pcm;
    expect(
      (pcm.sampleRate, pcm.channels),
      (format!.sampleRate, format!.channels),
    );
    expect(size % pcm.bytesPerFrame, 0);
    frames += size ~/ pcm.bytesPerFrame;
  });
  final terminal = decoder.events.firstWhere(
    (event) =>
        event.state == AudioState.completed || event.state == AudioState.failed,
  );
  try {
    await decoder.open(1, AudioStreamConfig(input: input));
    try {
      for (var i = 0; i < bytes.length; i += chunk) {
        final end = (i + chunk).clamp(0, bytes.length);
        await decoder.write(1, Uint8List.sublistView(bytes, i, end));
      }
      await decoder.endInput(1);
    } on AudioException catch (error) {
      // 解码失败事件可早于最后一个写入回执，仍要求收到真正的失败终态。
      if (error.code != 'inputClosed' && error.code != 'cancelled') rethrow;
      final result = await terminal.timeout(const Duration(seconds: 10));
      expect(result.state, AudioState.failed);
    }
    final result = await terminal.timeout(const Duration(seconds: 10));
    expect(result.generation, 1);
    return {
      'state': result.state.name,
      'code': result.error?.code,
      'message': result.error?.message,
      'rate': format?.sampleRate,
      'channels': format?.channels,
      'frames': frames,
    };
  } finally {
    await decoder.dispose();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('independent formats and incompatible concatenation', (
    tester,
  ) async {
    await tester.pump();
    final owner = await StreamAudioPlatform.instance.create();
    addTearDown(owner.dispose);
    final factory = owner as SequenceDecoderFactory;
    for (final ext in ['mp3', 'aac']) {
      final input = ext == 'mp3' ? const Mp3Input() : const AdtsInput();
      final fixtures = {
        'mono': (24000, 1, 'tone.$ext'),
        if (ext == 'mp3') 'stereo24': (24000, 2, 'tone_stereo24.mp3'),
        'stereo48': (48000, 2, 'tone_stereo.$ext'),
      };
      final files = <String, Uint8List>{};
      final controls = <String, Map<String, Object?>>{};
      for (final entry in fixtures.entries) {
        final (rate, channels, name) = entry.value;
        final bytes = (await rootBundle.load('assets/audio/$name')).buffer
            .asUint8List();
        files[entry.key] = bytes;
        final row = await measure(factory, input, bytes, 8192);
        debugPrint('FORMAT ${jsonEncode({'input': name, ...row})}');
        controls[entry.key] = row;
        expect(row['state'], 'completed');
        expect((row['rate'], row['channels']), (rate, channels));
        expect(row['frames'], greaterThan(0));
      }
      for (final a in files.keys) {
        for (final b in files.keys) {
          if (a == b) continue;
          final data = Uint8List.fromList([...files[a]!, ...files[b]!]);
          for (final chunk in [8192, 225]) {
            final row = await measure(factory, input, data, chunk);
            debugPrint(
              'FORMAT ${jsonEncode({'input': '$ext:$a+$b', 'chunk': chunk, ...row})}',
            );
            if (row['state'] == 'failed') {
              expect(row['code'], anyOf('unsupportedFormat', 'malformedInput'));
            }
          }
        }
      }
      // 复用同一个播放器连接，确认异常输入释放后能再次解码完整文件。
      final recovery = await measure(factory, input, files['mono']!, 225);
      expect(recovery, controls['mono']);
      debugPrint(
        'FORMAT ${jsonEncode({'input': '$ext:recovery', ...recovery})}',
      );
    }
  });
}
