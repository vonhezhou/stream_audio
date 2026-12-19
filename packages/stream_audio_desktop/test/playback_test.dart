import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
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
  void submit(Uint8List bytes) {}
  @override
  void pause(bool paused) {}
  @override
  void close() {}
}

void main() {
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
