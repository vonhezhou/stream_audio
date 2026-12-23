import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

final class _Desktop extends DesktopAudio {
  _Desktop(void Function(SendPort) worker) : super('test', worker, () => true);
}

void _exitOnCommand(SendPort client) {
  final commands = ReceivePort();
  client.send(commands.sendPort);
  commands.listen((_) => commands.close());
}

void _worker(SendPort client) =>
    runWorker(client, (_) => throw StateError('unexpected output'), null);

Matcher _fails(String code) =>
    throwsA(isA<AudioException>().having((e) => e.code, 'code', code));

Future<void> _receive(PcmInput format, int bytes) async {}

void main() {
  test('worker exit fails pending, existing and future decoders', () async {
    final connection = await _Desktop(_exitOnCommand).create();
    final factory = connection as SequenceDecoderFactory;
    final decoder = await factory.createDecoder(_receive);
    final other = await factory.createDecoder(_receive);
    final done = other.events.drain<void>();
    final disconnected = _fails('backendDisconnected');
    await expectLater(
      decoder.open(1, AudioStreamConfig(input: const Mp3Input())),
      disconnected,
    );
    await done;
    await expectLater(factory.createDecoder(_receive), disconnected);
    await expectLater(other.stop(1), disconnected);
    await connection.dispose();
  });

  test(
    'closing parent rejects new decoders before worker acknowledges',
    () async {
      final connection = await _Desktop(_worker).create();
      final factory = connection as SequenceDecoderFactory;
      final child = await factory.createDecoder(_receive);
      final done = child.events.drain<void>();
      final closing = connection.dispose();
      await expectLater(factory.createDecoder(_receive), _fails('disposed'));
      await expectLater(child.stop(1), _fails('disposed'));
      await child.dispose();
      await done;
      await closing;
    },
  );

  test('disposed decoder cannot submit to a live parent', () async {
    final connection = await _Desktop(_worker).create();
    addTearDown(connection.dispose);
    final decoder = await (connection as SequenceDecoderFactory).createDecoder(
      _receive,
    );
    await decoder.dispose();
    await expectLater(decoder.submit(1, 0, 2), _fails('disposed'));
  });
}
