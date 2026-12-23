import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'support/sequence_probe.dart';

// 与外部模拟器回采对照。非周期信号可分辨接缝处的插帧与丢帧。
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const direct = bool.fromEnvironment('DIRECT_AUDIO_TRACK');
  const slots = int.fromEnvironment('WAVE_REFILL_SLOTS');
  const delayed = bool.fromEnvironment('WAVE_REFILL_DELAY');
  const third = slots != 0 || bool.fromEnvironment('WAVE_THIRD_PCM');
  const cancelMiddle = bool.fromEnvironment('WAVE_CANCEL_MIDDLE');
  const splitFirst = bool.fromEnvironment('SPLIT_FIRST');
  const name = direct
      ? 'AudioTrack single write control'
      : 'single and split waveform controls';
  Future<void> play() async {
    if (delayed) expect(slots, isNot(0));
    if (slots != 0) {
      expect(slots, anyOf(2, 3));
      expect(Platform.isAndroid && !cancelMiddle && !direct, isTrue);
    }
    if (const bool.fromEnvironment('WAVE_IDLE')) {
      // 给外部采集器留出窗口观测时间。两组均在音轨创建前等待。
      debugPrint('WAVE_IDLE');
      await Future<void>.delayed(const Duration(seconds: 4));
    }
    final data = ByteData(24000 * 2);
    var seed = 123;
    for (var i = 0; i < 24000; i++) {
      if (i % 8 == 0) seed = (1664525 * seed + 1013904223) & 0xffffffff;
      data.setInt16(i * 2, (seed >> 19) - 4096, Endian.little);
    }
    const channel = MethodChannel('dev.streamaudio/example-reliability');
    if (direct) {
      expect(Platform.isAndroid, isTrue);
      final underruns = await channel.invokeMethod<int>(
        'playWaveControl',
        data.buffer.asUint8List(),
      );
      expect(underruns, 0);
      return;
    }
    // 仅作虚拟声卡首次输出对照。独立静音轨结束后才创建序列，不改动测试音频。
    if (const bool.fromEnvironment('WAVE_SILENT_CONTROL')) {
      expect(Platform.isAndroid, isTrue);
      final underruns = await channel.invokeMethod<int>(
        'playWaveControl',
        Uint8List(data.lengthInBytes),
      );
      expect(underruns, 0);
      debugPrint('WAVE_SILENT_CONTROL underruns=$underruns');
    }
    Future<void> prefill(int frames) async {
      final timer = Stopwatch()..start();
      while (true) {
        final written = await channel.invokeMethod<int>(
          'checkWavePrefill',
          data.buffer.asUint8List(0, frames * 2),
        );
        if (written == frames) return;
        if (timer.elapsed > const Duration(seconds: 3)) {
          fail('Only $written frames prefilled');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<List<int>> refillSample(int minimum) async {
      final timer = Stopwatch()..start();
      while (true) {
        final sample = (await channel.invokeListMethod<int>('waveRefill'))!;
        if (sample.first >= minimum) return sample;
        if (timer.elapsed > const Duration(seconds: 3)) {
          fail('Playback stalled before refill: $sample');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    final probe = SequenceProbe(StreamAudioPlatform.instance);
    StreamAudioPlatform.instance = probe;
    addTearDown(() => StreamAudioPlatform.instance = probe.backend);
    const cases = [
      [24000],
      [11999, if (third) 12575, 24000],
    ];
    final ordered = splitFirst ? cases.reversed : cases;
    for (final ends in ordered) {
      if (const bool.fromEnvironment('WAVE_STANDBY') && ends != ordered.first) {
        // 第一条音轨已释放。由外部测试进程在间隔内读取 AudioFlinger 待机状态。
        debugPrint('WAVE_STANDBY');
        await Future<void>.delayed(const Duration(seconds: 8));
      }
      final live = slots != 0 && ends.length == 3;
      final sequence = await AudioSequence.create(
        prefetchThirdPcm: third && slots != 2,
      );
      try {
        await sequence.pause();
        var start = 0;
        final streams = <SequenceStream>[];
        final withdraw = cancelMiddle && ends.length == 3;
        if (cancelMiddle) expect(third, isTrue);
        final refill = Stopwatch();
        for (final end in ends) {
          if (live && streams.length == 2) {
            await prefill(start);
            await sequence.resume();
            final before = await refillSample(5760);
            expect(before.first, lessThan(11999));
            expect(before[1], start);
            expect(before.last, 0);
            debugPrint('WAVE_REFILL slots=$slots before=$before');
            refill.start();
          }
          SequenceStream? unwanted;
          if (withdraw && streams.length == 1) {
            unwanted = await sequence.openStream(
              PcmInput(sampleRate: 48000, channels: 1),
            );
            // 与保留段不同的非零信号。旧输出只接收，不启动。
            await unwanted.write(Uint8List(576 * 2)..fillRange(0, 576 * 2, 7));
            await unwanted.endInput();
          }
          final stream = await sequence.openStream(
            PcmInput(sampleRate: 48000, channels: 1),
          );
          if (live && streams.length == 2 && delayed) {
            // 两组均在取得播放名额后才计首块供应延迟。
            final openedUs = refill.elapsedMicroseconds;
            await Future<void>.delayed(const Duration(milliseconds: 40));
            debugPrint(
              'WAVE_SUPPLY openedUs=$openedUs delayUs=${refill.elapsedMicroseconds - openedUs}',
            );
          }
          await stream.write(Uint8List.sublistView(data, start * 2, end * 2));
          await stream.endInput();
          streams.add(stream);
          start = end;
          if (unwanted != null) {
            expect(probe.output.markCount, 3);
            await unwanted.stop();
            expect((await unwanted.done).outcome, AudioOutcome.stopped);
          }
        }
        if (third) {
          final output = probe.output;
          expect(output.opened, hasLength(withdraw ? 2 : 1));
          expect(output.marked, [
            if (withdraw) ...List.filled(3, output.opened.first),
            ...List.filled(ends.length, output.opened.last),
          ]);
          expect(probe.output.decoderCount, 0);
        }
        var transferred = false;
        var underruns = 0;
        if (live) {
          refill.stop();
          final after = await refillSample(0);
          debugPrint(
            'WAVE_REFILL slots=$slots sealedUs=${refill.elapsedMicroseconds} after=$after',
          );
          underruns = after.last;
          transferred = after[1] > 12575;
          if (slots == 3) expect(after.first, lessThan(11999));
        } else {
          if (Platform.isAndroid) await prefill(24000);
          await sequence.resume();
        }
        if (Platform.isAndroid) {
          // 同轮校验接缝两侧的 6000 帧，保留最后 6000 帧避免自然排空影响计数。
          final timer = Stopwatch()..start();
          var previous = 0;
          while (true) {
            final sample = live
                ? await refillSample(0)
                : (await channel.invokeListMethod<int>('waveCursor'))!;
            final head = sample.first;
            expect(head, inInclusiveRange(previous, 23999));
            if (live && !transferred && sample[1] > 12575) {
              debugPrint('WAVE_TRANSFER firstObserved=$sample');
              transferred = true;
            }
            // 即使发生欠载也等播放完再判失败，保留完整波形以诊断插入量。
            if (sample.last > underruns) underruns = sample.last;
            if (head >= 18000) {
              debugPrint(
                'WAVE_TRACK requests=${ends.length} head=$head underruns=${sample.last}',
              );
              break;
            }
            if (timer.elapsed > const Duration(seconds: 3)) {
              fail('AudioTrack stopped at frame $head');
            }
            previous = head;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
        for (final stream in streams) {
          expect((await stream.done).outcome, AudioOutcome.completed);
        }
        expect(probe.output.openCount, withdraw ? 2 : 1);
        if (live) expect(transferred, isTrue);
        expect(underruns, 0, reason: 'AudioTrack underrun before final tail');
      } finally {
        await sequence.dispose();
      }
    }
  }

  // testWidgets 自身也可能启动渲染。独立进程使用普通 test 保持首帧未绘制。
  if (const bool.fromEnvironment('WAVE_DEFER_FRAME')) {
    test(name, play);
  } else {
    testWidgets(name, (tester) async {
      if (const bool.fromEnvironment('WAVE_DRAW_FRAME')) {
        await tester.pumpWidget(const SizedBox());
      }
      await play();
    });
  }
}
