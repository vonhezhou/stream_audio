import 'dart:ffi';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';
import 'package:stream_audio_windows/src/route.dart';
import 'package:stream_audio_windows/src/wave_out.dart';
import 'package:stream_audio_windows/stream_audio_windows.dart';

class Device implements PcmOutput {
  final data = <int>[];
  final pauses = <bool>[];
  int returned = 0;
  bool closed = false;
  bool failWrite = false;
  bool failClose = false;
  @override
  void submit(Uint8List bytes) {
    if (failWrite) throw const AudioException('nativeFailure', 'write');
    data.addAll(bytes);
  }

  @override
  int collect() {
    final n = returned;
    returned = 0;
    return n;
  }

  @override
  void pause(bool paused) => pauses.add(paused);
  @override
  void close() {
    closed = true;
    if (failClose) throw const AudioException('nativeFailure', 'reset');
  }
}

void main() {
  final pcm = PcmInput(sampleRate: 8000, channels: 2);
  AudioStreamConfig config({bool paused = false}) => AudioStreamConfig(
    input: pcm,
    startPaused: paused,
    buffers: AudioBufferLimits(
      maxWriteBytes: 33,
      inputCapacityBytes: 33,
      decodedCapacity: const Duration(milliseconds: 1),
      startupWatermark: const Duration(microseconds: 500),
      resumeWatermark: const Duration(milliseconds: 1),
    ),
  );
  late Device device;
  late List<Object> messages;
  late Worker worker;
  setUp(() {
    device = Device();
    messages = [];
    worker = Worker(messages.add, (_) => device);
  });
  tearDown(() => worker.close());

  test('paused byte cursor accepts only a position in the first outstanding block', () {
    int prefix(int returned, int reported, {int type = 4, int result = 0}) =>
        wavePrefixBytes(returned, 1920, (time, size) {
          expect(size, 12);
          expect(time[0], 4);
          time[0] = type;
          time[1] = reported;
          return result;
        });

    expect(prefix(1920, 2402), 482);
    expect(prefix(1920, 3840), 1920);
    expect(prefix(0xffffff00, 226), 482);
    expect(prefix(0x200000100, 738), 482);
    expect(prefix(1920, 1918), 0);
    expect(prefix(1920, 3842), 0);
    expect(prefix(0, 482, type: 1), 0);
    expect(prefix(0, 482, result: 5), 0);
  });

  for (final (hr, code) in [
    (0x88890004, 'routeChanged'),
    (0x88890010, 'mediaServicesReset'),
    (0x80004005, 'nativeFailure'),
  ]) {
    test('monitor registration reports $code and allows a new output', () {
      var attempts = 0;
      var opens = 0;
      worker = Worker(
        messages.add,
        (_) {
          opens++;
          return device;
        },
        watch: (_) {
          if (++attempts == 1) throw monitorFailure(hr.toSigned(32));
          return () {};
        },
      );
      worker.handle((1, 'open', 1, config()));
      final failure = messages.whereType<Reply>().single.$2!;
      expect(failure.code, code);
      expect(failure.message, contains('0x${hr.toRadixString(16)}'));
      expect(opens, 0);
      worker.handle((2, 'open', 2, config()));
      expect(messages.whereType<Reply>().last, (2, null));
      expect(opens, 1);
    });
  }

  for (final state in [
    AudioState.playing,
    AudioState.paused,
    AudioState.buffering,
    AudioState.draining,
  ]) {
    test(
      'output change during ${state.name} releases only the old generation',
      () {
        final listeners = <void Function(AudioException)>[];
        var closed = 0;
        worker = Worker(
          messages.add,
          (_) => device,
          watch: (listener) {
            listeners.add(listener);
            return () {
              closed++;
            };
          },
        );
        worker.handle((
          1,
          'open',
          1,
          config(paused: state == AudioState.paused),
        ));
        if (state != AudioState.buffering) {
          worker.handle((2, 'write', 1, Uint8List(32)));
        }
        if (state == AudioState.draining) {
          worker.handle((3, 'end', 1, null));
        } else if (state != AudioState.buffering) {
          worker.handle((3, 'write', 1, Uint8List(32)));
          worker.handle((4, 'write', 1, Uint8List(32)));
          expect(worker.pending, isNotNull);
        }
        final events = messages.whereType<AudioPlatformEvent>();
        expect(events.last.state, state);
        const change = AudioException('routeChanged', 'endpoint removed');
        listeners.first(change);
        expect(events.last.error?.code, change.code);
        expect(events.last.buffered, Duration.zero);
        expect(device.closed, isTrue);
        expect(closed, 1);
        expect(worker.pending, isNull);
        if (state == AudioState.playing || state == AudioState.paused) {
          expect(messages.whereType<Reply>().last, (4, change));
        }
        device = Device();
        worker.handle((5, 'open', 2, config()));
        listeners.first(change);
        worker.handle((6, 'write', 2, Uint8List(32)));
        worker.handle((7, 'end', 2, null));
        device.returned = 32;
        worker.pump();
        expect(events.where((e) => e.state == AudioState.failed), hasLength(1));
        expect(events.last.generation, 2);
        expect(events.last.state, AudioState.completed);
        expect(closed, 2);
      },
    );
  }

  test('transfer owns only selected bytes and keeps packet boundaries', () {
    final data = Uint8List.fromList([0, 1, 2, 3, 4]);
    final packets = [
      Uint8List.sublistView(data, 1, 3),
      Uint8List.sublistView(data, 3, 4),
    ];
    final raw = Payload(Uint8List.sublistView(data, 1, 4));
    final batch = Payload.packets(packets);
    data.fillRange(0, data.length, 0);
    packets.clear();
    expect(raw.materialize(), [1, 2, 3]);
    expect(batch.materialize(), [
      [1, 2],
      [3],
    ]);
  });

  test('device failure preserves the cause for a blocked writer', () {
    worker.handle((1, 'open', 1, config(paused: true)));
    for (var i = 2; i <= 4; i++) {
      worker.handle((i, 'write', 1, Uint8List(32)));
    }
    device.failWrite = true;
    worker.handle((5, 'pause', 1, false));
    expect(
      messages.whereType<Reply>().firstWhere((r) => r.$1 == 4).$2?.code,
      'nativeFailure',
    );
    expect(
      messages.whereType<AudioPlatformEvent>().last.error?.code,
      'nativeFailure',
    );
    expect(device.closed, isTrue);
  });

  test('wraparound, split frames, recovery watermark and drain', () {
    final p = Playback(1, pcm, config(), device, messages.add);
    final data = Uint8List.fromList(List.generate(84, (i) => i));
    p.accept(data.sublist(0, 15));
    p.pump(0);
    expect(device.data, isEmpty);
    p.accept(data.sublist(15, 33));
    p.pump(1);
    expect(device.data, data.sublist(0, 32));
    device.returned = 32;
    p.pump(2);
    expect(p.last, AudioState.buffering);
    p.accept(data.sublist(33, 60));
    p.pump(3);
    expect(device.data.length, 32);
    p.accept(data.sublist(60));
    p.pump(4);
    expect(device.data.length, 64);
    p.end(5);
    expect(p.pump(6), isFalse);
    device.returned = 32;
    expect(p.pump(7), isFalse);
    expect(device.data, data);
    device.returned = 20;
    expect(p.pump(8), isTrue);
    expect(p.duration(p.played).inMicroseconds, 2625);
  });

  test('paused backpressure releases on stop and stale stop cannot close next generation', () {
    worker.handle((1, 'open', 1, config(paused: true)));
    worker.handle((2, 'write', 1, Uint8List(32)));
    worker.handle((3, 'write', 1, Uint8List(33)));
    worker.handle((4, 'write', 1, Uint8List(33)));
    expect(messages.whereType<Reply>().map((r) => r.$1), [1, 2, 3]);
    expect(device.data, isEmpty);
    worker.handle((5, 'stop', 1, null));
    expect(
      messages.whereType<Reply>().firstWhere((r) => r.$1 == 4).$2?.code,
      'cancelled',
    );
    expect(device.closed, isTrue);
    device = Device();
    worker.handle((6, 'open', 2, config()));
    worker.handle((7, 'stop', 1, null));
    expect(device.closed, isFalse);
    worker.handle((8, 'write', 2, Uint8List(3)));
    worker.handle((9, 'end', 2, null));
    expect(messages.whereType<Reply>().last.$2?.code, 'truncatedInput');
    expect(device.closed, isTrue);
  });

  test('resume unblocks a pending write only after device return', () {
    worker.handle((1, 'open', 1, config(paused: true)));
    for (var i = 2; i <= 4; i++) {
      worker.handle((i, 'write', 1, Uint8List(32)));
    }
    worker.handle((5, 'pause', 1, false));
    expect(messages.whereType<Reply>().map((r) => r.$1), [1, 2, 3, 5]);
    device.returned = 32;
    worker.pump();
    expect(messages.whereType<Reply>().last, (4, null));
    worker.handle((6, 'end', 1, null));
    device.returned = 32;
    worker.pump();
    expect(device.closed, isFalse);
    device.returned = 32;
    worker.pump();
    expect(device.closed, isTrue);
    final event = messages.whereType<AudioPlatformEvent>().last;
    expect(event.state, AudioState.completed);
    expect(event.position.inMilliseconds, 3);
  });

  test('paused drain suspends watchdog, resumed stall fails', () {
    final p = Playback(1, pcm, config(), device, messages.add);
    p.accept(Uint8List(32));
    p.pump(0);
    p.end(1);
    p.pause(true, 2);
    expect(p.pump(20000), isFalse);
    p.pause(false, 20001);
    expect(device.pauses, [true, false]);
    expect(p.pump(20002), isFalse);
    expect(
      () => p.pump(30001),
      throwsA(
        isA<AudioException>().having((e) => e.code, 'code', 'outputStalled'),
      ),
    );
  });

  test('cleanup failure cannot publish completed or reuse device', () {
    worker.handle((1, 'open', 1, config()));
    device.failClose = true;
    worker.handle((2, 'end', 1, null));
    expect(
      messages.whereType<AudioPlatformEvent>().last.state,
      AudioState.failed,
    );
    worker.handle((3, 'open', 2, config()));
    expect(messages.whereType<Reply>().last.$2?.code, 'nativeFailure');
  });

  test(
    'real isolate rejects invalid AAC config without opening WinMM',
    () async {
      final connection = await StreamAudioWindows().create();
      try {
        await expectLater(
          connection.open(
            1,
            AudioStreamConfig(
              input: AacPacketInput(
                audioSpecificConfig: Uint8List.fromList([0x2b, 8]),
              ),
            ),
          ),
          throwsA(
            isA<AudioException>().having(
              (e) => e.code,
              'code',
              'unsupportedFormat',
            ),
          ),
        );
      } finally {
        await connection.dispose();
      }
    },
  );
}
