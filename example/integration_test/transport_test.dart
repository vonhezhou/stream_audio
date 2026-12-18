import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';
import 'package:stream_audio_platform_interface/src/native_data.dart';

import 'opus_packets_test.dart' show opusFixture;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const channelData = bool.fromEnvironment('STREAM_AUDIO_CHANNEL_DATA');
  testWidgets(
    'engine detach frees undelivered FFI payloads across engine-local IDs',
    (_) async {
      const harness = MethodChannel('dev.streamaudio/example-reliability');
      for (var round = 0; round < 20; round++) {
        final owner =
            (await harness.invokeMapMethod('dataEngineCreate'))!['dataOwner']
                as int;
        final data = NativeAudioData(owner);
        try {
          final token = data.publish([Uint8List(1048576)]);
          await harness.invokeMethod<void>('dataEngineDestroy');
          data.drop(token);
          expect(
            () => data.publish([Uint8List(1)]),
            throwsA(isA<AudioException>()),
          );
        } finally {
          await harness.invokeMethod<void>('dataEngineDestroy');
        }
      }
    },
    skip: !Platform.isAndroid,
  );
  testWidgets('requested transport is negotiated explicitly', (_) async {
    final connection = await MethodChannelStreamAudioPlatform().create();
    try {
      expect(connection.copiesInputSynchronously, !channelData);
    } finally {
      await connection.dispose();
    }
  });

  inputReuseTests();

  testWidgets(
    'native tickets reject cross-player use, replay and disposed owners',
    (_) async {
      const control = MethodChannel('dev.streamaudio/control');
      final players = <Map<dynamic, dynamic>>[];
      Future<void> call(
        Map<dynamic, dynamic> player,
        String method, [
        Map<String, Object> extra = const {},
      ]) => control.invokeMethod(method, {
        'playerId': player['playerId'],
        'generation': 1,
        ...extra,
      });
      try {
        for (var i = 0; i < 2; i++) {
          final player = (await control.invokeMapMethod('create', {
            'protocol': 1,
            'nativeData': true,
          }))!;
          players.add(player);
          await call(player, 'open', {
            'config': AudioStreamConfig(
              input: PcmInput(sampleRate: 24000, channels: 1),
              startPaused: true,
            ).toMessage(),
          });
        }
        expect(players[0]['dataOwner'], isNot(players[1]['dataOwner']));
        final data = NativeAudioData(players[0]['dataOwner'] as int);
        final token = data.publish([Uint8List(48)]);
        await expectLater(
          call(players[1], 'writeNative', {'token': token}),
          throwsA(isA<PlatformException>()),
        );
        await call(players[0], 'writeNative', {'token': token});
        await expectLater(
          call(players[0], 'writeNative', {'token': token}),
          throwsA(isA<PlatformException>()),
        );
        final queued = data.publish([Uint8List(48)]);
        await call(players[0], 'dispose');
        data.drop(queued);
        expect(
          () => data.publish([Uint8List(48)]),
          throwsA(isA<AudioException>()),
        );
      } finally {
        for (final player in players) {
          await call(player, 'dispose');
        }
      }
    },
  );
}

void inputReuseTests() {
  testWidgets('public bytes and packet lists can be reused immediately', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      var stream = await player.start(
        AudioStreamConfig(input: const AdtsInput()),
      );
      final data = Uint8List.fromList(
        (await rootBundle.load('assets/audio/tone.aac')).buffer.asUint8List(),
      );
      final writing = stream.write(data);
      data.fillRange(0, data.length, 0);
      await writing;
      await stream.endInput();
      expect(
        (await stream.done.timeout(const Duration(seconds: 10))).outcome,
        AudioOutcome.completed,
      );
      expect(stream.snapshot.position.inMicroseconds, 384000);
      stream = await player.start(
        AudioStreamConfig(input: OpusPacketInput(channels: 1)),
      );
      final packets = await opusFixture(1);
      final packetWriting = stream.writePackets(packets);
      for (final packet in packets) {
        packet.fillRange(0, packet.length, 0);
      }
      packets.clear();
      await packetWriting;
      await stream.endInput();
      expect(
        (await stream.done.timeout(const Duration(seconds: 10))).outcome,
        AudioOutcome.completed,
      );
      expect(stream.snapshot.position.inMicroseconds, 300000);
    } finally {
      await player.dispose();
    }
  });
}
