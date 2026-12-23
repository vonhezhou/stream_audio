import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:stream_audio_desktop/src/compressed.dart';
import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

final class _Device implements PcmOutput {
  int returned = 0;

  @override
  int collect() {
    final bytes = returned;
    returned = 0;
    return bytes;
  }

  @override
  void submit(Uint8List bytes) {
    blocks.add(bytes.length);
    data.addAll(bytes);
  }

  final blocks = <int>[];
  final data = <int>[];
  @override
  void pause(bool paused) {}
  @override
  void close() => closes++;
  int closes = 0;
}

final class _ProgressDevice extends _Device implements PcmPartialCredit {}

final class _PartialDevice extends _Device implements PcmFreezeCursor {
  int prefix = 0;
  bool paused = false;

  @override
  void pause(bool paused) => this.paused = paused;

  @override
  int frozenPrefixBytes(int returnedBytes) {
    expect(paused, isTrue);
    expect(returnedBytes, 3840);
    return prefix;
  }
}

final class _LostOutput extends _Device implements PcmFreezeCursor {
  static const lost = AudioException('routeChanged', 'Output changed');

  @override
  int frozenPrefixBytes(int returnedBytes) => throw lost;
}

final class _Filter extends _Device implements PcmLookahead {
  @override
  bool needsInput = true;
  @override
  bool hasPendingTail = true;
  int finishes = 0;

  @override
  void finish() {
    finishes++;
    needsInput = false;
  }
}

final class _PhaseDevice extends _Device implements PcmPhaseOutput, PcmRoute {
  @override
  Object routeIdentity = (12, 44100);
  int restores = 0;
  @override
  int frozenPrefixBytes(int returnedBytes) => 4;
  @override
  (Uint8List, int) savePhase() => (Uint8List.fromList([1, 2, 3, 4]), 1);
  @override
  void restore((Uint8List, int) state) {
    expect(state.$1, [1, 2, 3, 4]);
    restores++;
  }
}

void main() {
  test('reject endpoint or format replacement before any retained PCM is submitted', () {
    final config = AudioStreamConfig(
      input: PcmInput(sampleRate: 48000, channels: 2),
    );
    for (final route in [(13, 44100), (12, 48000)]) {
      for (final same in [true, false]) {
        final outputs = [
          _PhaseDevice(),
          _PhaseDevice()..routeIdentity = route,
          _PhaseDevice()..routeIdentity = route,
        ];
        var index = 0;
        final messages = <Object>[];
        final worker = Worker(messages.add, (_) => outputs[index++]);
        addTearDown(worker.close);
        worker.handle((1, 'open', 7, config));
        worker.handle((2, 'write', 7, Uint8List(19200)));
        worker.handle((3, 'freezePcm', 7, null));
        worker.handle((4, 'stop', 7, null));
        worker.handle((5, 'open', 8, (config, 7, 1, same)));
        expect(
          (messages.last as (int, AudioException)).$2.code,
          'routeChanged',
        );
        expect(outputs[1].restores, 0);
        expect(outputs[1].data, isEmpty);
        expect(outputs[1].closes, 1);
        worker.handle((6, 'open', 9, config));
        worker.handle((7, 'write', 9, Uint8List(19200)));
        expect(outputs[2].data, hasLength(19200));
      }
    }
  });

  test('a second recovery checks the frozen route without reusing phase', () {
    final config = AudioStreamConfig(
      input: PcmInput(sampleRate: 48000, channels: 2),
    );
    for (final route in [(12, 44100), (13, 44100), (12, 48000)]) {
      final outputs = [
        _PhaseDevice(),
        _PhaseDevice(),
        _PhaseDevice()..routeIdentity = route,
        _PhaseDevice()..routeIdentity = route,
      ];
      var index = 0;
      final messages = <Object>[];
      final worker = Worker(messages.add, (_) => outputs[index++]);
      addTearDown(worker.close);
      worker.handle((1, 'open', 7, config));
      worker.handle((2, 'write', 7, Uint8List(19200)));
      worker.handle((3, 'freezePcm', 7, null));
      expect(messages.last, (3, 1));
      worker.handle((4, 'stop', 7, null));
      worker.handle((5, 'open', 8, (config, 7, 1, true)));
      expect(outputs[1].restores, 1);
      // 当前保留段在开流回执到达前被停止，后继沿用同一次冻结。
      worker.handle((6, 'stop', 8, null));
      worker.handle((7, 'open', 9, (config, 7, 1, false)));
      expect(outputs[2].restores, 0);
      if (route == outputs.first.routeIdentity) {
        worker.handle((8, 'write', 9, Uint8List(19200)));
        expect(outputs[2].data, hasLength(19200));
        worker.handle((9, 'stop', 9, null));
      } else {
        expect(
          messages.whereType<(int, AudioException)>().map(
            (reply) => (reply.$1, reply.$2.code),
          ),
          [(7, 'routeChanged')],
        );
        expect(outputs[2].closes, 1);
      }
      worker.handle((10, 'open', 10, config));
      worker.handle((11, 'write', 10, Uint8List(19200)));
      expect(outputs[3].data, hasLength(19200));
    }
  });

  test('failed open cannot erase the route of a pending survivor', () {
    final config = AudioStreamConfig(
      input: PcmInput(sampleRate: 48000, channels: 2),
    );
    final replacement = _PhaseDevice()..routeIdentity = (14, 44100);
    final messages = <Object>[];
    var opens = 0;
    final worker = Worker(
      messages.add,
      (_) => switch (++opens) {
        1 => _PhaseDevice(),
        2 => throw const AudioException('nativeFailure', 'Open failed'),
        _ => replacement,
      },
    );
    addTearDown(worker.close);
    worker.handle((1, 'open', 7, config));
    worker.handle((2, 'write', 7, Uint8List(19200)));
    worker.handle((3, 'freezePcm', 7, null));
    worker.handle((4, 'stop', 7, null));
    worker.handle((5, 'open', 8, (config, 7, 1, true)));
    // 主动停止可能先于建连失败回执抵达序列，后继仍会尝试重开。
    worker.handle((6, 'stop', 8, null));
    worker.handle((7, 'open', 9, (config, 7, 1, false)));
    expect(
      messages.whereType<(int, AudioException)>().map(
        (reply) => (reply.$1, reply.$2.code),
      ),
      [(5, 'nativeFailure'), (7, 'routeChanged')],
    );
    expect(replacement.closes, 1);
    expect(replacement.data, isEmpty);
  });

  test(
    'phase is consumed once only by the matching frozen generation and format',
    () {
      final config = AudioStreamConfig(
        input: PcmInput(sampleRate: 48000, channels: 2),
      );
      final changed = AudioStreamConfig(
        input: PcmInput(sampleRate: 44100, channels: 2),
      );
      for (final open in <Object>[
        config,
        (config, 7, 1, true),
        (config, 6, 1, true),
        (config, 7, 1, false),
        (config, 7, 2, true),
        (changed, 7, 1, true),
      ]) {
        final devices = <_PhaseDevice>[];
        final messages = <Object>[];
        final worker = Worker(messages.add, (_) {
          devices.add(_PhaseDevice());
          return devices.last;
        });
        addTearDown(worker.close);
        worker.handle((1, 'open', 7, config));
        worker.handle((2, 'write', 7, Uint8List(19200)));
        worker.handle((3, 'freezePcm', 7, null));
        expect(messages.last, (3, 1));
        worker.handle((4, 'stop', 7, null));
        worker.handle((5, 'open', 8, open));
        expect(devices[1].restores, open == (config, 7, 1, true) ? 1 : 0);
        worker.handle((6, 'stop', 8, null));
        worker.handle((7, 'open', 9, (config, 7, 1, true)));
        expect(devices[2].restores, 0);
      }
    },
  );

  test(
    'sealed lookahead retains join window while the device has ample audio',
    () {
      final input = PcmInput(sampleRate: 48000, channels: 2);
      final device = _Filter()..needsInput = false;
      final events = <AudioPlatformEvent>[];
      final p = Playback(
        1,
        input,
        AudioStreamConfig(input: input),
        device,
        events.add,
      );
      addTearDown(p.close);
      p.accept(DecodedWrite(Uint8List(4800 * 4)));
      p.markPcm(0);
      p.pump(0);
      expect(events.last.pcmInputNeededAtBytes, isNull);
      expect(p.delay(0), greaterThan(1));
      device.returned = 2879 * 4;
      p.pump(60);
      expect(events.last.pcmInputNeededAtBytes, isNull);
      expect(p.delay(60), 1);
      expect(p.delay(100), greaterThan(1));
      device.returned = 4;
      p.pump(101);
      expect(p.delay(101), greaterThan(1));
      expect(events.last.pcmInputNeededAtBytes, 4800 * 4);
      expect(p.played, 2880 * 4);
      expect(device.finishes, 0);
    },
  );

  test('late refill only shortens polling while playback progresses', () {
    final input = PcmInput(sampleRate: 48000, channels: 2);
    final device = _Filter()..needsInput = false;
    final p = Playback(
      1,
      input,
      AudioStreamConfig(input: input),
      device,
      (_) {},
    );
    addTearDown(p.close);
    p.accept(Uint8List(4800 * 4));
    p.pump(0);
    expect(p.remainingDelay(5, 0, 8000), 5);
    device.returned = 960 * 4;
    p.pump(20);
    expect(p.remainingDelay(5, 0, 2800), 3);
    expect(p.remainingDelay(5, 0, 8000), 0);
    final previous = p.played;
    p.pump(28);
    expect(p.remainingDelay(5, previous, 8000), 5);
    device.returned = p.scheduled;
    p.pump(100);
    expect(p.remainingDelay(100, previous, 8000), 100);
  });

  test(
    'lookahead batches ready frames without freeing pending decoder credit',
    () {
      final input = PcmInput(sampleRate: 48000, channels: 2);
      final device = _Filter()..needsInput = false;
      final p = Playback(
        1,
        input,
        AudioStreamConfig(
          input: input,
          buffers: AudioBufferLimits(
            decodedCapacity: const Duration(milliseconds: 25),
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        ),
        device,
        (_) {},
      );
      addTearDown(p.close);
      final data = Uint8List.fromList(List.generate(1800 * 4, (i) => i % 251));
      final write = DecodedWrite(data);
      expect(p.accept(write), isFalse);
      p.pump(0);
      expect(device.blocks, [960 * 4, 240 * 4]);
      expect(p.scheduled, 1200 * 4);
      expect(write.offset, p.scheduled);
      expect(p.accept(write), isFalse);
      device.returned = 600 * 4;
      p.pump(12, afterCollect: (_) => expect(p.accept(write), isTrue));
      expect(device.blocks.last, 600 * 4);
      expect(device.data, data);
      expect(p.scheduled, 1200 * 4);
      expect(p.freezePcm(13), 600);
      expect(device.finishes, 0);
    },
  );

  test(
    'lookahead refills on partial device credit and signals tail before drain',
    () {
      final input = PcmInput(sampleRate: 48000, channels: 2);
      final device = _Filter()..needsInput = false;
      final events = <AudioPlatformEvent>[];
      final p = Playback(
        1,
        input,
        AudioStreamConfig(
          input: input,
          buffers: AudioBufferLimits(
            decodedCapacity: const Duration(milliseconds: 40),
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        ),
        device,
        events.add,
      );
      addTearDown(p.close);
      final write = DecodedWrite(Uint8List(2382 * 4));
      expect(p.accept(write), isFalse);
      p.pump(0);
      device.returned = 462 * 4;
      p.pump(25, afterCollect: (_) => expect(p.accept(write), isTrue));
      expect(device.data.length, 2382 * 4);
      expect(p.scheduled, 1920 * 4);
      expect(events.last.pcmInputNeededAtBytes, isNull);
      p.markPcm(26);
      p.pump(26);
      expect(events.last.pcmInputNeededAtBytes, 2382 * 4);
      expect(p.played, 462 * 4);
      expect(device.finishes, 0);
    },
  );

  for (final prior in [0, 32]) {
    test(
      'decoded successor uses first credit with $prior frames already free',
      () {
        final input = PcmInput(sampleRate: 48000, channels: 2);
        final device = _Filter()..needsInput = false;
        final p = Playback(
          1,
          input,
          AudioStreamConfig(
            input: input,
            buffers: AudioBufferLimits(
              decodedCapacity: const Duration(milliseconds: 15),
              startupWatermark: Duration.zero,
              resumeWatermark: Duration.zero,
            ),
          ),
          device,
          (_) {},
        );
        addTearDown(p.close);
        final head = Uint8List(720 * 4);
        final tail = Uint8List.fromList(List.generate(200 * 4, (i) => i % 251));
        expect(p.accept(DecodedWrite(head)), isTrue);
        p.pump(0);
        p.markPcm(1);
        device.returned = prior * 4;
        p.pump(1);
        final pending = DecodedWrite(tail);
        expect(p.accept(pending), isFalse);
        device.returned = (47 - prior) * 4;
        p.pump(2, afterCollect: (_) => expect(p.accept(pending), isFalse));
        expect(device.blocks, [720 * 4, 47 * 4]);
        expect(p.scheduled, p.decoded);
        device.returned = 153 * 4;
        p.pump(5, afterCollect: (_) => expect(p.accept(pending), isTrue));
        expect(device.data, [...head, ...tail]);
        expect(p.scheduled, p.decoded);
        expect(device.finishes, 0);
      },
    );
  }

  test('accepted decoder tail reaches lookahead before the next marker', () {
    final input = PcmInput(sampleRate: 48000, channels: 2);
    for (final tail in [33, 50]) {
      final device = _Filter()..needsInput = false;
      final p = Playback(
        1,
        input,
        AudioStreamConfig(
          input: input,
          buffers: AudioBufferLimits(
            decodedCapacity: const Duration(milliseconds: 15),
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        ),
        device,
        (_) {},
      );
      addTearDown(p.close);
      final data = Uint8List.fromList(List.generate(1152 * 4, (i) => i % 251));
      final write = DecodedWrite(data);
      expect(p.accept(write), isFalse);
      p.pump(0);
      device.returned = (432 - tail) * 4;
      p.pump(8, afterCollect: (_) => expect(p.accept(write), isFalse));
      expect(device.data.length, (1152 - tail) * 4);
      device.returned = 170 * 4;
      p.pump(12, afterCollect: (_) => expect(p.accept(write), isTrue));
      expect(device.data, data);
      expect(p.scheduled, (550 + tail) * 4);
      expect(p.freezePcm(13), 602 - tail);
      expect(device.finishes, 0);
    }
  });

  test(
    'lookahead holds credit across starvation and flushes once after resume',
    () {
      final input = PcmInput(sampleRate: 48000, channels: 2);
      final device = _Filter();
      final events = <AudioPlatformEvent>[];
      final p = Playback(
        1,
        input,
        AudioStreamConfig(
          input: input,
          buffers: AudioBufferLimits(
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        ),
        device,
        events.add,
      );
      addTearDown(p.close);
      p.accept(DecodedWrite(Uint8List(4)));
      p.pump(0);
      expect(p.pump(12000), isFalse);
      expect(p.delay(12000), isNull);
      p.accept(DecodedWrite(Uint8List(4)));
      p.pump(12001);
      expect(device.blocks, [4, 4]);
      expect(p.played, 0);
      expect(p.scheduled, 8);
      p.markPcm(12002);
      p.pump(12002);
      expect(events.last.pcmInputNeededAtBytes, 8);
      expect(events.last.position, Duration.zero);
      p.pause(true, 12003);
      p.accept(DecodedWrite(Uint8List(4)));
      p.end(12004);
      expect(p.pump(12004), isFalse);
      expect(device.finishes, 0);
      p.pause(false, 12005);
      expect(p.pump(12005), isFalse);
      expect(device.data.length, 12);
      expect(device.finishes, 1);
      expect(p.pump(12006), isFalse);
      device.returned = 12;
      expect(p.pump(12007), isTrue);
      expect(device.finishes, 1);
      expect(p.played, 12);
    },
  );

  test(
    'withdrawal checks the route even before paused PCM reaches the driver',
    () {
      final old = _LostOutput();
      final next = _Device();
      final messages = <Object>[];
      final worker = Worker(messages.add, (_) => old.closes == 0 ? old : next);
      addTearDown(worker.close);
      final input = PcmInput(sampleRate: 24000, channels: 1);
      worker.handle((
        1,
        'open',
        1,
        AudioStreamConfig(input: input, startPaused: true),
      ));
      worker.handle((2, 'write', 1, Uint8List(4800)));
      worker.handle((3, 'markPcm', 1, null));
      worker.handle((4, 'freezePcm', 1, null));
      expect(old.data, isEmpty);
      expect(messages.last, (4, _LostOutput.lost));
      final failed = messages
          .whereType<AudioPlatformEvent>()
          .where((event) => event.state == AudioState.failed)
          .single;
      expect(failed.error, _LostOutput.lost);
      expect(old.closes, 1);
      worker.handle((5, 'open', 2, AudioStreamConfig(input: input)));
      final fresh = Uint8List(4800)..fillRange(0, 4800, 7);
      worker.handle((6, 'write', 2, fresh));
      expect(next.data, fresh);
    },
  );

  test('unsealed output times out only while the driver owns PCM', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final limits = AudioBufferLimits(
      decodedCapacity: const Duration(milliseconds: 20),
      startupWatermark: Duration.zero,
      resumeWatermark: Duration.zero,
    );
    final device = _Device();
    final p = Playback(
      1,
      input,
      AudioStreamConfig(input: input, buffers: limits),
      device,
      (_) {},
    );
    addTearDown(p.close);
    p.accept(Uint8List(960));
    p.pump(0);
    device.returned = 960;
    p.pump(20);
    // 网络断供后首次提交不应沿用上一块的进度时间。
    p.pump(30000);
    final write = DecodedWrite(Uint8List(1920));
    expect(p.accept(write), isFalse);
    p.pump(40000);
    p.pause(true, 49000);
    p.pump(70000);
    p.pause(false, 70000);
    p.pump(79999);
    device.returned = 2;
    p.pump(80000);
    expect(p.accept(write), isFalse);
    p.pump(89999);
    expect(
      () => p.pump(90000),
      throwsA(
        isA<AudioException>().having((e) => e.code, 'code', 'outputStalled'),
      ),
    );
  });

  test(
    'freeze uses whole stereo frames without freeing driver-owned bytes',
    () {
      final input = PcmInput(sampleRate: 48000, channels: 2);
      final device = _PartialDevice();
      final playback = Playback(
        1,
        input,
        AudioStreamConfig(input: input),
        device,
        (_) {},
      );
      addTearDown(playback.close);
      playback.accept(Uint8List(7680));
      playback.markPcm(0);
      playback.pump(0);
      device.returned = 3840;
      device.prefix = 964;
      expect(playback.freezePcm(25), 1201);
      final available = playback.free;
      for (final invalid in [-4, 962, 3844]) {
        device.prefix = invalid;
        expect(playback.freezePcm(26), 960);
        expect(playback.free, available);
      }
      expect(playback.played, 3840);
      expect(playback.scheduled, 3840);
      device.returned = 3840;
      expect(playback.freezePcm(27), 1920);
      expect(playback.free, available + 3840);
    },
  );

  for (final duringWatch in [true, false]) {
    test('rejects route loss while opening (watch=$duringWatch)', () {
      const lost = AudioException('routeChanged', 'Endpoint removed');
      final config = AudioStreamConfig(
        input: PcmInput(sampleRate: 24000, channels: 1),
      );
      final listeners = <void Function(AudioException)>[];
      final devices = <_Device>[];
      var cancelled = 0;
      final messages = <Object>[];
      final worker = Worker(
        messages.add,
        (_) {
          if (listeners.length == 1 && !duringWatch) listeners.first(lost);
          final device = _Device();
          devices.add(device);
          return device;
        },
        watch: (listener) {
          listeners.add(listener);
          if (listeners.length == 1 && duringWatch) listener(lost);
          return () => cancelled++;
        },
      );
      addTearDown(worker.close);
      worker.handle((1, 'open', 1, config));
      expect(messages, [(1, lost)]);
      expect(cancelled, 1);
      expect(devices, hasLength(duringWatch ? 0 : 1));
      if (devices.isNotEmpty) expect(devices.single.closes, 1);
      worker.handle((2, 'open', 2, config));
      listeners.first(lost);
      worker.handle((3, 'write', 2, Uint8List(4800)));
      expect(devices.last.data, hasLength(4800));
      expect(messages.whereType<Reply>().last, (3, null));
    });
  }

  test('failed unwatch closes the output and releases a blocked write', () {
    final device = _Device();
    final messages = <Object>[];
    late void Function(AudioException) invalidate;
    final worker = Worker(
      messages.add,
      (_) => device,
      watch: (callback) {
        invalidate = callback;
        return () => throw const AudioException('nativeFailure', 'Unwatch');
      },
    );
    addTearDown(worker.close);
    final config = AudioStreamConfig(
      input: PcmInput(sampleRate: 24000, channels: 1),
      startPaused: true,
      buffers: AudioBufferLimits(
        maxWriteBytes: 480,
        inputCapacityBytes: 480,
        decodedCapacity: const Duration(milliseconds: 20),
        startupWatermark: const Duration(milliseconds: 20),
        resumeWatermark: const Duration(milliseconds: 20),
      ),
    );
    worker.handle((1, 'open', 1, config));
    for (var id = 2; id <= 5; id++) {
      worker.handle((id, 'write', 1, Uint8List(480)));
    }
    expect(worker.pending?.$1, 5);
    messages.clear();
    const lost = AudioException('routeChanged', 'Device lost');
    invalidate(lost);
    invalidate(lost);
    final failure = messages.whereType<AudioPlatformEvent>().single;
    expect(messages, [failure, (5, lost)]);
    expect(failure.connectionLost, isTrue);
    expect(failure.state, AudioState.failed);
    expect(failure.error, lost);
    expect(failure.buffered, Duration.zero);
    expect(worker.pending, isNull);
    expect(device.closes, 1);
    expect(device.data, isEmpty);
  });

  test(
    'pending raw PCM completes a split frame before deciding to rebuffer',
    () {
      final device = _Device();
      final messages = <Object>[];
      final worker = Worker(messages.add, (_) => device);
      addTearDown(worker.close);
      final config = AudioStreamConfig(
        input: PcmInput(sampleRate: 24000, channels: 1),
        buffers: AudioBufferLimits(
          maxWriteBytes: 480,
          inputCapacityBytes: 480,
          decodedCapacity: const Duration(milliseconds: 20),
          startupWatermark: const Duration(milliseconds: 20),
          resumeWatermark: const Duration(milliseconds: 20),
        ),
      );
      worker.handle((1, 'open', 1, config));
      final bytes = Uint8List.fromList(List.generate(1442, (n) => n % 251));
      void write(int id, int from, int to) => worker.handle((
        id,
        'write',
        1,
        Uint8List.sublistView(bytes, from, to),
      ));
      write(2, 0, 480);
      write(3, 480, 960);
      write(4, 960, 961);
      write(5, 961, 1441);
      expect(device.data, bytes.take(960));
      expect(worker.pending?.$1, 5);
      messages.clear();
      device.returned = 960;
      worker.pump();
      expect(messages.whereType<Reply>(), [(5, null)]);
      expect(device.data, bytes.take(1440));
      expect(
        messages.whereType<AudioPlatformEvent>().map((e) => e.state),
        isNot(contains(AudioState.buffering)),
      );
      write(6, 1441, 1442);
      worker.handle((7, 'end', 1, null));
      expect(device.data, bytes);
      device.returned = 482;
      worker.pump();
      expect(
        messages.whereType<AudioPlatformEvent>().last.state,
        AudioState.completed,
      );
    },
  );

  test(
    'worker refills a pending decoded block before classifying starvation',
    () {
      final input = PcmInput(sampleRate: 24000, channels: 1);
      final device = _Device();
      final messages = <Object>[];
      final worker = Worker(messages.add, (_) => device);
      addTearDown(worker.close);
      final limits = AudioBufferLimits(
        decodedCapacity: const Duration(milliseconds: 20),
        startupWatermark: Duration.zero,
        resumeWatermark: Duration.zero,
      );
      final p = Playback(
        1,
        input,
        AudioStreamConfig(input: input, buffers: limits),
        device,
        messages.add,
      );
      worker.current = p;
      final write = DecodedWrite(Uint8List(2880));
      expect(p.accept(write), isFalse);
      worker.pending = (42, write);
      worker.pump();
      for (var n = 2; n <= 3; n++) {
        device.returned = 960;
        worker.pump();
        expect(device.data.length, 960 * n);
        expect(p.running, isTrue);
      }
      expect(messages.whereType<Reply>(), [(42, null)]);
    },
  );

  test(
    'decoded writes share scheduled capacity and resume at exact byte offset',
    () {
      final input = PcmInput(sampleRate: 24000, channels: 1);
      final limits = AudioBufferLimits(
        decodedCapacity: const Duration(milliseconds: 20),
        startupWatermark: Duration.zero,
        resumeWatermark: Duration.zero,
      );
      final device = _Device();
      final p = Playback(
        1,
        input,
        AudioStreamConfig(input: input, buffers: limits),
        device,
        (_) {},
      );
      addTearDown(p.close);
      final source = Uint8List.fromList(List.generate(1440, (n) => n % 251));
      final write = DecodedWrite(source);
      expect(p.accept(write), isFalse);
      p.pump(0);
      expect(p.accept(write), isFalse);
      expect(device.data, source.take(960));
      device.returned = 960;
      p.pump(20);
      expect(p.accept(write), isTrue);
      p.markPcm(20);
      p.pump(20);
      expect(device.data, source);
    },
  );
  test('decoder window copies reused FFI blocks and rejects evicted audio', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final limits = AudioBufferLimits();
    final window = DecodeWindow((_) {})..begin(1);
    final data = Uint8List(65536)..fillRange(0, 65536, 7);
    window.push(input, data, limits);
    data.fillRange(0, data.length, 9);
    expect(
      () => window.push(input, data, limits),
      throwsA(isA<AudioException>()),
    );
    window.waiting = false;
    window.push(input, data, limits);
    expect(window.read(65534, 4), [7, 7, 9, 9]);
    expect(window.read(89534, 4), [9, 9, 9, 9]);
    expect(() => window.read(0, 4), throwsA(isA<AudioException>()));
  });
  test('reopening a decoder discards unaccepted audio and old offsets', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final limits = AudioBufferLimits();
    final events = <Object>[];
    final window = DecodeWindow(events.add)..begin(2);
    window.push(input, Uint8List.fromList([1, 2, 3, 4]), limits);
    window.begin(3);
    expect(() => window.read(0, 2), throwsA(isA<AudioException>()));
    window.push(input, Uint8List.fromList([5, 6]), limits);
    expect(window.read(0, 2), [5, 6]);
    expect(() => window.read(2, 2), throwsA(isA<AudioException>()));
    expect(events, [(2, input, 4), (3, input, 2)]);
  });

  test('PCM boundaries submit short tails with no padding or device drain', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final output = _Device();
    final events = <AudioPlatformEvent>[];
    final p = Playback(
      1,
      input,
      AudioStreamConfig(input: input),
      output,
      events.add,
    );
    addTearDown(p.close);
    final samples = Uint8List.fromList(List.generate(2200, (i) => i % 251));
    for (final range in [(0, 482), (482, 2200)]) {
      p.accept(Uint8List.sublistView(samples, range.$1, range.$2));
      p.markPcm(0);
      expect(p.pump(0), isFalse);
    }
    expect(output.data, samples);
    output.returned = 482;
    expect(p.pump(2), isFalse);
    expect(events.last.position.inMicroseconds, 241 * 1000000 ~/ 24000);
    expect(p.freezePcm(3), 241);
    p.pause(false, 4);
    output.returned = 1718;
    expect(p.pump(5), isFalse);
    p.end(6);
    expect(p.pump(6), isTrue);
  });
  test('keep a partial successor together while the previous audio drains', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final device = _Device();
    final p = Playback(
      1,
      input,
      AudioStreamConfig(input: input),
      device,
      (_) {},
    );
    addTearDown(p.close);
    final data = Uint8List.fromList(List.generate(4032, (i) => i % 251));
    p.accept(Uint8List.sublistView(data, 0, 2880));
    p.markPcm(0);
    p.pump(0);
    // 前段尚有 60 ms。后继 12 ms 加一个字节，未凑满输出块。
    p.accept(Uint8List.sublistView(data, 2880, 3457));
    p.pump(1);
    expect(device.data, data.take(2880));
    device.returned = 960;
    p.pump(20);
    expect(device.data, data.take(2880));
    // 首段只剩 20 ms 时，迟到的第二块补齐半帧，合并后可立即交付 20 ms。
    device.returned = 960;
    p.pump(40);
    expect(device.data, data.take(2880));
    p.accept(Uint8List.sublistView(data, 3457));
    p.pump(41);
    expect(device.data, data.take(3840));
    p.markPcm(42);
    p.pump(42);
    expect(device.data, data);
    p.end(42);
    device.returned = 2112;
    expect(p.pump(84), isTrue);
  });

  test(
    'short third chunk bypasses merging only on the last returned frame',
    () {
      // Linux 跨界跟踪中两次早交的剩余帧数。只改变首次收包后驱动归还的帧数。
      for (final remaining in [672, 1106]) {
        for (final held in [0, 1]) {
          final input = PcmInput(sampleRate: 48000, channels: 2);
          final device = _Device();
          final p = Playback(
            1,
            input,
            AudioStreamConfig(input: input),
            device,
            (_) {},
          );
          addTearDown(p.close);
          const firstTwo = (11520 + 1152) * 4;
          final data = Uint8List.fromList(
            List.generate(firstTwo + 4608, (i) => i % 251),
          );
          p.accept(Uint8List.sublistView(data, 0, 46080));
          p.markPcm(0);
          p.pump(0);
          p.accept(Uint8List.sublistView(data, 46080, firstTwo));
          p.markPcm(1);
          p.pump(1);
          device.returned = firstTwo - remaining * 4;
          p.pump(265);
          expect(p.scheduled, remaining * 4);
          p.accept(Uint8List.sublistView(data, firstTwo, firstTwo + 2304));
          device.returned = (remaining - held) * 4;
          p.pump(266);
          expect(device.data, hasLength(firstTwo + (held == 0 ? 2304 : 0)));
          p.accept(Uint8List.sublistView(data, firstTwo + 2304));
          p.pump(267);
          p.markPcm(268);
          p.pump(268);
          expect(device.data, data);
          p.end(269);
          device.returned = 4608 + held * 4;
          expect(p.pump(300), isTrue);
        }
      }
    },
  );

  test('three queued markers cap admission until actual consumption', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final device = _Device();
    final events = <AudioPlatformEvent>[];
    final p = Playback(
      1,
      input,
      AudioStreamConfig(input: input),
      device,
      events.add,
    );
    addTearDown(p.close);
    for (var i = 0; i < 3; i++) {
      p.accept(Uint8List(1152));
      p.markPcm(0);
      p.pump(0);
    }
    expect(device.data, hasLength(3456));
    expect(() => p.markPcm(0), throwsA(isA<AudioException>()));
    device.returned = 2304;
    p.pump(48);
    expect(events.last.position, const Duration(milliseconds: 48));
    p.accept(Uint8List(1152));
    p.markPcm(48);
    p.pump(48);
    expect(device.data, hasLength(4608));
  });

  test(
    'poll short triples until progress stalls and release only consumed PCM',
    () {
      final input = PcmInput(sampleRate: 24000, channels: 1);
      final device = _Device();
      final events = <AudioPlatformEvent>[];
      final p = Playback(
        1,
        input,
        AudioStreamConfig(input: input),
        device,
        events.add,
      );
      addTearDown(p.close);
      for (var i = 0; i < 3; i++) {
        p.accept(Uint8List(1152));
        p.markPcm(0);
      }
      p.pump(0);
      expect(p.delay(0), Platform.isLinux ? 8 : 5);
      p.pump(40);
      expect(p.delay(40), Platform.isLinux ? 18 : 5);
      expect(events.last.position, Duration.zero);
      device.returned = 1150;
      p.pump(41);
      expect(p.delay(41), Platform.isLinux ? 8 : 5);
      expect(() => p.markPcm(41), throwsA(isA<AudioException>()));
      device.returned = 2;
      p.pump(42);
      expect(events.last.position, const Duration(milliseconds: 24));
      expect(p.delay(42), 1);
    },
  );

  test('only device-submitted successors allow slower triple polling', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final device = _Device();
    final config = AudioStreamConfig(
      input: input,
      buffers: AudioBufferLimits(
        decodedCapacity: const Duration(milliseconds: 60),
        startupWatermark: Duration.zero,
        resumeWatermark: Duration.zero,
      ),
    );
    final p = Playback(1, input, config, device, (_) {});
    addTearDown(p.close);
    for (var i = 0; i < 3; i++) {
      p.accept(Uint8List(1152));
      p.markPcm(0);
    }
    p.pump(0);
    // 两段后继共 48 ms，设备仅接收 36 ms。逐步归还至恰好可提交 40 ms。
    expect(p.delay(0), 5);
    device.returned = 190;
    p.pump(4);
    expect(p.delay(4), 5);
    device.returned = 2;
    p.pump(5);
    expect(p.delay(5), Platform.isLinux ? 8 : 5);
  });

  test('poll near a short queued successor without releasing it early', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final device = _Device();
    final events = <AudioPlatformEvent>[];
    final p = Playback(
      1,
      input,
      AudioStreamConfig(input: input),
      device,
      events.add,
    );
    addTearDown(p.close);
    p.accept(Uint8List(4800));
    p.markPcm(0);
    p.accept(Uint8List(1152));
    p.markPcm(0);
    p.pump(0);
    expect(p.delay(0), greaterThan(1));
    device.returned = 4798;
    p.pump(99);
    expect(p.delay(99), 1);
    expect(p.delay(140), greaterThan(1));
    expect(events.last.position, lessThan(const Duration(milliseconds: 100)));
    device.returned = 2;
    p.pump(141);
    expect(events.last.position, const Duration(milliseconds: 100));
    expect(p.delay(141), greaterThan(1));
  });

  for (final (wholeBlocks, decoded) in [
    (true, false),
    (false, false),
    (false, true),
  ]) {
    test('small PCM capacity refills before empty, wholeBlocks=$wholeBlocks, '
        'decoded=$decoded', () {
      final input = PcmInput(sampleRate: 24000, channels: 1);
      final device = _Device();
      final p = Playback(
        1,
        input,
        AudioStreamConfig(
          input: input,
          buffers: AudioBufferLimits(
            decodedCapacity: const Duration(milliseconds: 8),
            startupWatermark: Duration.zero,
            resumeWatermark: Duration.zero,
          ),
        ),
        device,
        (_) {},
      );
      addTearDown(p.close);
      const perMs = 48;
      final data = Uint8List.fromList(List.generate(24 * perMs, (i) => i));
      // 独立解码写入时，后续数据仍在上游等待容量。
      final pending = decoded ? DecodedWrite(data) : null;
      expect(p.accept(pending ?? data), !decoded);
      p.pump(0);
      expect(p.scheduled, 8 * perMs);
      if (wholeBlocks) expect(device.blocks.first, lessThan(p.scheduled));
      var now = 0;
      var returned = 0;
      var block = 0;
      expect(p.delay(40), 5);
      while (p.length > 0 ||
          (pending != null && pending.offset < data.length)) {
        now += p.delay(now)!;
        expect(now * perMs, lessThan(device.data.length));
        if (wholeBlocks) {
          while (returned + device.blocks[block] <= now * perMs) {
            returned += device.blocks[block++];
          }
        } else {
          returned = now * perMs;
        }
        device.returned = returned - p.played;
        p.pump(
          now,
          afterCollect: (_) {
            if (pending != null && pending.offset < data.length) {
              p.accept(pending);
            }
          },
        );
        expect(p.scheduled, lessThanOrEqualTo(8 * perMs));
      }
      expect(device.data, data);
      p.end(now);
      device.returned = p.scheduled;
      expect(p.pump(24), isTrue);
    });
  }

  for (final ms in [15, 30, 40]) {
    test(
      'short direct output at ${ms}ms refills a quarter without overcommitting',
      () {
        final input = PcmInput(sampleRate: 48000, channels: 1);
        final device = _ProgressDevice();
        final capacity = Duration(milliseconds: ms);
        final bytes = ms * 96;
        final quarter = bytes ~/ 4;
        final p = Playback(
          1,
          input,
          AudioStreamConfig(
            input: input,
            buffers: AudioBufferLimits(
              decodedCapacity: capacity,
              startupWatermark: capacity,
              resumeWatermark: capacity,
            ),
          ),
          device,
          (_) {},
        );
        addTearDown(p.close);
        final data = Uint8List.fromList(
          List.generate(bytes * 2, (i) => i % 251),
        );
        final pending = DecodedWrite(data);
        expect(p.accept(pending), isFalse);
        p.pump(0);
        expect(device.data.length, bytes);
        device.returned = quarter;
        p.pump(4, afterCollect: (_) => expect(p.accept(pending), isFalse));
        expect(device.data, hasLength(bytes + quarter));
        expect(device.data, data.take(bytes + quarter));
        expect(p.scheduled, bytes);
        // 刚补满时也要给异步回执留出下一轮查询，不能等完整一块。
        expect(p.delay(4), ms ~/ 8);
        if (Platform.isLinux && ms >= 20) {
          expect(p.delay(4, refill: true), ms ~/ 8);
        }
        expect(p.delay(44), 5);
      },
    );
  }

  test('whole-block outputs and larger direct queues retain their cadence', () {
    final input = PcmInput(sampleRate: 48000, channels: 1);
    for (final (device, ms) in [(_Device(), 20), (_ProgressDevice(), 50)]) {
      final capacity = Duration(milliseconds: ms);
      final p = Playback(
        1,
        input,
        AudioStreamConfig(
          input: input,
          buffers: AudioBufferLimits(
            decodedCapacity: capacity,
            startupWatermark: capacity,
            resumeWatermark: capacity,
          ),
        ),
        device,
        (_) {},
      );
      addTearDown(p.close);
      final bytes = ms * 96;
      p.accept(Uint8List(bytes));
      p.pump(0);
      expect(device.blocks, ms == 20 ? [960, 960] : [1920, 1920]);
      expect(p.length, ms == 20 ? 0 : 960);
      p.end(1);
      p.pump(1);
      expect(device.data, hasLength(bytes));
    }
  });

  test('raw PCM retains its device cadence and polls promptly near EOF', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final device = _Device();
    final playback = Playback(
      1,
      input,
      AudioStreamConfig(input: input),
      device,
      (_) {},
    );
    addTearDown(playback.close);
    playback.accept(Uint8List(4800));
    playback.pump(0);
    expect(playback.delay(0), Platform.isLinux ? 20 : 5);
    playback.end(1);
    device.returned = 4800 - input.bytesPerFrame;
    expect(playback.pump(99), isFalse);
    expect(playback.delay(99), 5);
    device.returned = input.bytesPerFrame;
    expect(playback.pump(100), isTrue);
  });

  test('a blocked decoder can refill returned frames in the same pump', () {
    final input = PcmInput(sampleRate: 24000, channels: 1);
    final device = _Device();
    final playback = Playback(
      1,
      input,
      AudioStreamConfig(input: const AdtsInput()),
      device,
      (_) {},
    );
    addTearDown(playback.close);
    playback.accept(Uint8List(playback.free));
    playback.pump(0);
    final queued = playback.scheduled;
    final block = Uint8List(480 * input.bytesPerFrame);
    expect(playback.accept(block), isFalse);
    device.returned = block.length;
    playback.pump(
      20,
      afterCollect: (_) {
        expect(playback.accept(block), isTrue);
        expect(playback.accept(block), isFalse);
      },
    );
    expect(playback.played, block.length);
    expect(playback.scheduled, queued);
    expect(playback.length, 0);
  });

  test('partial returns coalesce only while the device has ample audio', () {
    final input = PcmInput(sampleRate: 24000, channels: 2);
    final device = _Device();
    final playback = Playback(
      1,
      input,
      AudioStreamConfig(input: const AdtsInput()),
      device,
      (_) {},
    );
    addTearDown(playback.close);
    playback.accept(Uint8List(playback.free));
    playback.pump(0);
    expect(playback.free, 0);
    device.returned = input.bytesPerFrame;
    playback.pump(1);
    expect(playback.free, input.bytesPerFrame);
    expect(playback.delay(1, refill: true), Platform.isLinux ? 20 : 1);
    final paced = Platform.isLinux || Platform.isWindows;
    expect(playback.delay(1), paced ? 20 : 5);

    // 仅计算设备持有的余量。剩余 40 ms 时必须提前唤醒。
    device.returned = playback.scheduled - 960 * input.bytesPerFrame;
    playback.pump(460);
    expect(playback.delay(460, refill: true), Platform.isLinux ? 10 : 1);
    expect(playback.delay(460), paced ? 10 : 5);
    playback.pause(true, 461);
    playback.pump(461);
    expect(playback.delay(461), isNull);
    playback.pause(false, 500);
    device.returned = playback.scheduled - input.bytesPerFrame;
    playback.pump(540);
    expect(playback.delay(540, refill: true), 1);
    playback.end(541);
    expect(playback.pump(541), isFalse);
    expect(playback.delay(541), 5);
    device.returned = input.bytesPerFrame;
    expect(playback.pump(542), isTrue);
    expect(playback.duration(playback.played).inMilliseconds, 500);
  });
}
