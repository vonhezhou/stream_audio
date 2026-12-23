import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_example/fixtures/pcm_tone.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final input = PcmInput(sampleRate: 24000, channels: 1);
  late AudioSequence sequence;
  setUp(() async {
    sequence = await AudioSequence.create();
  });
  tearDown(() async => sequence.dispose());
  Future<SequenceStream> segment(Uint8List data) async {
    final s = await sequence.openStream(input);
    await s.write(Uint8List.sublistView(data, 0, 1));
    await s.write(Uint8List.sublistView(data, 1));
    await s.endInput();
    return s;
  }

  if (Platform.isMacOS || Platform.isIOS || Platform.isAndroid) {
    testWidgets('third PCM slot retains both sides of a cancelled middle', (
      _,
    ) async {
      await sequence.dispose();
      sequence = await AudioSequence.create(prefetchThirdPcm: true);
      await sequence.pause();
      final first = await segment(Uint8List(4800));
      final middle = await segment(Uint8List(2400));
      final third = await segment(Uint8List(1152))
          .timeout(const Duration(seconds: 3));
      var admitted = false;
      final waiting = sequence.openStream(input).then((stream) {
        admitted = true;
        return stream;
      });
      await Future<void>.delayed(Duration.zero);
      expect(admitted, isFalse);
      await middle.stop();
      expect((await middle.done).outcome, AudioOutcome.stopped);
      final fourth = await waiting.timeout(const Duration(seconds: 3));
      await fourth.write(Uint8List(576));
      await fourth.endInput();
      expect(sequence.currentStream, first);
      await sequence.resume();
      for (final (stream, ms) in [(first, 100), (third, 24), (fourth, 12)]) {
        expect((await stream.done).outcome, AudioOutcome.completed);
        expect(stream.snapshot!.position, Duration(milliseconds: ms));
      }
    });
  }

  testWidgets('adjacent PCM splits maintain exact segment clocks', (_) async {
    final data = pcmTone(frames: 24000);
    final a = await segment(Uint8List.sublistView(data, 0, 23998));
    final b = await segment(Uint8List.sublistView(data, 23998));
    expect(sequence.currentStream, a);
    expect(b.snapshot, isNull);
    expect((await a.done).outcome, AudioOutcome.completed);
    expect(sequence.currentStream, b);
    expect((await b.done).outcome, AudioOutcome.completed);
    expect(a.snapshot!.position.inMicroseconds, 11999 * 1000000 ~/ 24000);
    expect(b.snapshot!.position.inMicroseconds, 12001 * 1000000 ~/ 24000);
  });
  testWidgets('sub-batch PCM tail reports starvation and recovers', (_) async {
    final stream = await sequence.openStream(input);
    // 先提交 200 ms，再单独写入不足一次调度批量的 5 ms。
    final starved = stream.snapshots.firstWhere(
      (s) => s.state == AudioState.buffering && s.position > Duration.zero,
    );
    await stream.write(pcmTone(frames: 4800));
    await stream.write(pcmTone(frames: 120));
    final snapshot = await starved.timeout(const Duration(seconds: 3));
    expect(snapshot.position.inMilliseconds, 205);
    await stream.write(pcmTone(frames: 4800));
    await stream.endInput();
    expect((await stream.done).outcome, AudioOutcome.completed);
    expect(stream.snapshot!.position.inMilliseconds, 405);
  });

  testWidgets('short tail below startup drains after pause and resume', (
    _,
  ) async {
    await sequence.pause();
    final a = await segment(pcmTone(frames: 24));
    final b = await segment(pcmTone(frames: 48));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(sequence.currentStream, a);
    await sequence.resume();
    expect((await a.done).outcome, AudioOutcome.completed);
    expect((await b.done).outcome, AudioOutcome.completed);
    expect(b.snapshot!.position.inMicroseconds, 2000);
  });
  testWidgets('incomplete successor frame leaves paused head intact', (
    _,
  ) async {
    await sequence.pause();
    final a = await segment(pcmTone(frames: 7200));
    final b = await sequence.openStream(input);
    final events = b.snapshots.toList();
    await b.write(Uint8List(1));
    await expectLater(
      b.endInput(),
      throwsA(
        isA<AudioException>().having((e) => e.code, 'code', 'truncatedInput'),
      ),
    );
    expect((await b.done).outcome, AudioOutcome.failed);
    final last = (await events).last;
    expect(last.state, AudioState.failed);
    expect(last.error?.code, 'truncatedInput');
    expect(last.position, Duration.zero);
    await sequence.resume();
    expect((await a.done).outcome, AudioOutcome.completed);
    expect(a.snapshot!.position.inMilliseconds, 300);
  });

  testWidgets('cancel a submitted successor during pause', (_) async {
    await sequence.pause();
    final a = await segment(pcmTone(frames: 7200));
    final b = await segment(pcmTone(frames: 1200));
    final events = b.snapshots.toList();
    await b.stop();
    expect((await events).last.state, AudioState.stopped);
    expect(b.snapshot!.position, Duration.zero);
    expect((await b.done).outcome, AudioOutcome.stopped);
    await sequence.resume();
    expect((await a.done).outcome, AudioOutcome.completed);
    expect(a.snapshot!.position.inMilliseconds, 300);
  });

  testWidgets(
    'successor sees the same paused PCM capacity and can be withdrawn',
    (_) async {
      await sequence.dispose();
      sequence = await AudioSequence.create(
        buffers: AudioBufferLimits(
          maxWriteBytes: 4800,
          inputCapacityBytes: 4800,
          decodedCapacity: const Duration(milliseconds: 100),
          resumeWatermark: const Duration(milliseconds: 80),
        ),
      );
      await sequence.pause();
      final a = await sequence.openStream(input);
      await a.write(pcmTone(frames: 2400));
      await a.write(pcmTone(frames: 2400));
      await a.endInput();
      final b = await sequence.openStream(input);
      var settled = false;
      final check = expectLater(
        b.write(pcmTone(frames: 2400)).whenComplete(() {
          settled = true;
        }),
        throwsA(
          isA<AudioException>().having(
            (error) => error.code,
            'code',
            'cancelled',
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(
        settled,
        isFalse,
        reason: 'a separate prefetch queue would have accepted this batch',
      );
      await b.stop();
      await check;
      await sequence.resume();
      expect((await a.done).outcome, AudioOutcome.completed);
      expect(a.snapshot!.position.inMilliseconds, 200);
    },
  );
}
