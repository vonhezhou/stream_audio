import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';

import 'ogg_opus_test.dart' show fixture;
import 'opus_packets_test.dart' show opusFixture;

Future<void> _finish(AudioStream stream, int frames) async {
  await stream.endInput();
  final result = await stream.done.timeout(const Duration(seconds: 15));
  expect(
    result.outcome,
    AudioOutcome.completed,
    reason: result.error?.toString(),
  );
  expect(stream.snapshot.position.inMicroseconds, frames * 1000000 ~/ 48000);
  expect(stream.snapshot.buffered, Duration.zero);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Desktop reports both Opus routes and an available decoder', (
    _,
  ) async {
    final caps = await StreamAudioPlayer.capabilities();
    expect(caps.inputs, containsAll(['oggOpus', 'opusPackets']));
    expect(
      Platform.isLinux ? caps.systemDecoders : caps.softwareDecoders,
      contains('opus'),
    );
  });

  for (final channels in [1, 2]) {
    final name = channels == 1 ? 'mono' : 'stereo';
    testWidgets('Ogg $name trims pre-skip and tail for both mappings', (
      _,
    ) async {
      final player = await StreamAudioPlayer.create();
      try {
        for (final suffix in ['', '_mapping1']) {
          final data = await fixture('$name$suffix');
          final s = await player.start(
            AudioStreamConfig(input: const OggOpusInput()),
          );
          for (var i = 0; i < data.length;) {
            final end = min(data.length, i + (i < 100 ? 1 : 137));
            await s.write(Uint8List.sublistView(data, i, end));
            i = end;
          }
          await _finish(s, 14400);
        }
      } finally {
        await player.dispose();
      }
    });
    testWidgets('raw Opus $name retains all samples across packet batches', (
      _,
    ) async {
      final player = await StreamAudioPlayer.create();
      try {
        final packets = await opusFixture(channels);
        for (final batch in [1, 4, 64]) {
          final s = await player.start(
            AudioStreamConfig(input: OpusPacketInput(channels: channels)),
          );
          for (var i = 0; i < packets.length; i += batch) {
            await s.writePackets(
              packets.sublist(i, min(i + batch, packets.length)),
            );
          }
          await _finish(s, 14400);
        }
      } finally {
        await player.dispose();
      }
    });
  }

  testWidgets('2.5 ms and 120 ms packets drain through a smaller PCM buffer', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    try {
      for (final (name, channels, frames) in [
        ('short', 1, 1800),
        ('long', 2, 86400),
      ]) {
        final s = await player.start(
          AudioStreamConfig(
            input: OpusPacketInput(channels: channels),
            buffers: AudioBufferLimits(
              decodedCapacity: const Duration(milliseconds: 40),
              startupWatermark: Duration.zero,
              resumeWatermark: Duration.zero,
            ),
          ),
        );
        await s.writePackets(await opusFixture(channels, name: name));
        await _finish(s, frames);
      }
    } finally {
      await player.dispose();
    }
  });

  testWidgets('Ogg speech starts before EOF and recovers after starvation', (
    _,
  ) async {
    final data = await fixture('speech_8s');
    final player = await StreamAudioPlayer.create();
    try {
      final s = await player.start(
        AudioStreamConfig(
          input: const OggOpusInput(),
          buffers: AudioBufferLimits(
            inputCapacityBytes: 8192,
            maxWriteBytes: 8192,
            decodedCapacity: const Duration(milliseconds: 100),
            resumeWatermark: const Duration(milliseconds: 80),
          ),
        ),
      );
      final gap = s.snapshots.firstWhere(
        (e) => e.state == AudioState.buffering && e.position > Duration.zero,
      );
      for (var i = 0; i < data.length; i += 8192) {
        await s
            .write(Uint8List.sublistView(data, i, min(i + 8192, data.length)))
            .timeout(const Duration(seconds: 5));
        if (i == 8192) {
          await gap.timeout(const Duration(seconds: 5));
          expect(s.snapshot.inputClosed, isFalse);
          await Future<void>.delayed(const Duration(milliseconds: 250));
          expect(s.snapshot.state, AudioState.buffering);
        }
      }
      await _finish(s, 384000);
    } finally {
      await player.dispose();
    }
  });

  testWidgets('bad packet and chained Ogg fail, then same player reopens', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    final data = await fixture('mono');
    try {
      for (final input in <AudioInput>[
        OpusPacketInput(channels: 1),
        const OggOpusInput(),
      ]) {
        final s = await player.start(AudioStreamConfig(input: input));
        try {
          if (input is OpusPacketInput) {
            await s.writePackets([
              Uint8List.fromList([3]),
            ]);
          } else {
            await s.write(data);
            await s.write(data);
          }
          await s.endInput();
        } on AudioException catch (e) {
          expect(e.code, anyOf('malformedInput', 'inputClosed'));
        }
        final result = await s.done.timeout(const Duration(seconds: 5));
        expect(result.error?.code, 'malformedInput');
        final next = await player.start(AudioStreamConfig(input: input));
        if (input is OpusPacketInput) {
          await next.writePackets(await opusFixture(1));
        } else {
          await next.write(data);
        }
        await _finish(next, 14400);
      }
    } finally {
      await player.dispose();
    }
  });

  testWidgets('Ogg cancellation interrupts header read and full output slot', (
    _,
  ) async {
    final player = await StreamAudioPlayer.create();
    final data = await fixture('speech_8s');
    try {
      for (var i = 0; i < 6; i++) {
        final s = await player.start(
          AudioStreamConfig(input: const OggOpusInput(), startPaused: true),
        );
        await s.write(i.isEven ? data.sublist(0, 9) : data);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await s.stop().timeout(const Duration(seconds: 3));
        expect((await s.done).outcome, AudioOutcome.stopped);
      }
      await _finish(
        await player.start(
          AudioStreamConfig(input: const OggOpusInput(), startPaused: true),
        ),
        0,
      );
    } finally {
      await player.dispose();
    }
  });

  testWidgets('stop cancels an Ogg write blocked by paused output', (_) async {
    final data = await fixture('speech_8s');
    final player = await StreamAudioPlayer.create();
    try {
      final s = await player.start(
        AudioStreamConfig(
          input: const OggOpusInput(),
          startPaused: true,
          buffers: AudioBufferLimits(
            inputCapacityBytes: 8192,
            maxWriteBytes: 8192,
            decodedCapacity: const Duration(milliseconds: 40),
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        ),
      );
      var finished = false;
      final writing = () async {
        try {
          for (var i = 0; i < data.length; i += 8192) {
            await s.write(
              Uint8List.sublistView(data, i, min(i + 8192, data.length)),
            );
          }
          return null;
        } on AudioException catch (e) {
          return e.code;
        } finally {
          finished = true;
        }
      }();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(finished, isFalse);
      await s.stop();
      expect(await writing.timeout(const Duration(seconds: 3)), 'cancelled');
    } finally {
      await player.dispose();
    }
  });

  testWidgets('paused Ogg and raw Opus retain EOF until resume', (_) async {
    final player = await StreamAudioPlayer.create();
    try {
      for (final input in <AudioInput>[
        const OggOpusInput(),
        OpusPacketInput(channels: 1),
      ]) {
        final s = await player.start(
          AudioStreamConfig(input: input, startPaused: true),
        );
        if (input is OpusPacketInput) {
          await s.writePackets(await opusFixture(1));
        } else {
          await s.write(await fixture('mono'));
        }
        await s.endInput();
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(s.snapshot.state, AudioState.paused);
        expect(s.snapshot.position, Duration.zero);
        await s.resume();
        await _finish(s, 14400);
      }
    } finally {
      await player.dispose();
    }
  });
}
