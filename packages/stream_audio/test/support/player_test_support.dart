import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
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
  Stream<AudioPlatformEvent> get events {
    if (eventError case final error?) throw error;
    return controller.stream;
  }

  Object? eventError;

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
