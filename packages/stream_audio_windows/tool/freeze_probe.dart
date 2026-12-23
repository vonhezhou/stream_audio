import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:stream_audio_desktop/worker.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';
import 'package:stream_audio_windows/src/route.dart';

/// 仅与 tool/m10/check_windows_freeze.sh 的动态库桩配套使用。
Future<void> main() async {
  final messages = <Object>[];
  final session = WindowsSession();
  final worker = Worker(
    messages.add,
    session.open,
    watch: session.watch,
    checkRoute: session.checkRoute,
  );
  final library = DynamicLibrary.open(
    File(Platform.resolvedExecutable).parent.uri
        .resolve('stream_audio_route.dll')
        .toFilePath(),
  );
  final change = library
      .lookupFunction<Void Function(Int32), void Function(int)>('change');
  final changeOnPosition = library
      .lookupFunction<Void Function(Int32), void Function(int)>(
        'change_on_position',
      );
  final returnBlocks = library
      .lookupFunction<Void Function(Uint32, Int32), void Function(int, int)>(
        'return_blocks',
      );
  const reasons = [
    (1, 'routeChanged'),
    (2, 'audioInterrupted'),
    (3, 'mediaServicesReset'),
    (0, ''),
  ];
  var generation = 0;
  try {
    for (final paused in [false, true]) {
      final config = AudioStreamConfig(
        input: PcmInput(sampleRate: 48000, channels: 1),
        startPaused: paused,
      );
      for (final (code, error) in reasons) {
        generation++;
        messages.clear();
        worker.handle((1, 'open', generation, config));
        worker.handle((2, 'write', generation, Uint8List(9600)));
        worker.handle((3, 'markPcm', generation, null));
        // 播放中在取样期间触发，覆盖命令入口复核之后的变化。预排时没有驱动游标。
        if (code != 0) {
          if (paused) {
            change(code);
          } else {
            changeOnPosition(code);
          }
        }
        worker.handle((4, 'freezePcm', generation, null));
        final reply = messages.last;
        if (code == 0) {
          if (reply != (4, paused ? 0 : 241)) {
            throw StateError('Invalid stable cursor: $reply');
          }
          // 在新输出仍然存活时处理之前排队的回调。
          await Future<void>.delayed(Duration.zero);
          if (worker.current?.generation != generation) {
            throw StateError('Late failure reached replacement');
          }
          worker.handle((5, 'stop', generation, null));
        } else {
          if (reply is! Reply || reply.$1 != 4 || reply.$2?.code != error) {
            throw StateError('Expected $error, got $reply');
          }
          final failed = messages
              .whereType<AudioPlatformEvent>()
              .where((x) => x.state == AudioState.failed)
              .single;
          if (failed.generation != generation ||
              failed.error?.code != error ||
              worker.current != null) {
            throw StateError('Incorrect terminal event');
          }
        }
        stdout.writeln('PASS paused=$paused reason=$code reply=$reply');
      }
    }
    for (final command in ['end', 'markPcm']) {
      for (final (code, error) in reasons) {
        generation++;
        messages.clear();
        final config = AudioStreamConfig(
          input: PcmInput(sampleRate: 48000, channels: 1),
        );
        worker.handle((1, 'open', generation, config));
        worker.handle((2, 'write', generation, Uint8List(9600)));
        worker.handle((3, command, generation, null));
        // 第一块正常归还。最后四块在同一轮归还，最后一次解除准备时触发通知。
        returnBlocks(1, 0);
        worker.pump();
        messages.clear();
        returnBlocks(4, code);
        worker.pump();
        final event = messages.whereType<AudioPlatformEvent>().single;
        final expected = code != 0
            ? AudioState.failed
            : command == 'end'
            ? AudioState.completed
            : AudioState.buffering;
        if (event.state != expected ||
            event.generation != generation ||
            (event.error?.code ?? '') != error ||
            event.position != Duration(milliseconds: code == 0 ? 100 : 20) ||
            event.buffered != Duration.zero ||
            (worker.current != null) != (expected == AudioState.buffering)) {
          throw StateError(
            'Expected $command $error, got ${event.state} '
            '${event.error} at ${event.position}',
          );
        }
        if (worker.current != null) {
          worker.handle((4, 'stop', generation, null));
        }
        stdout.writeln('PASS $command reason=$code state=${event.state}');
      }
    }
    var failures = 0;
    for (final op in ['write', 'pause', 'resume', 'markPcm', 'end']) {
      for (final (code, error) in reasons) {
        generation++;
        final config = AudioStreamConfig(
          input: PcmInput(sampleRate: 48000, channels: 1),
        );
        worker.handle((1, 'open', generation, config));
        worker.handle((2, 'write', generation, Uint8List(9600)));
        if (op == 'resume') worker.handle((3, 'pause', generation, true));
        if (op == 'end') {
          // 所有缓冲已正常归还，设备在等待迟到的 EOF 期间失效。
          returnBlocks(5, 0);
          worker.pump();
        }
        messages.clear();
        if (code != 0) change(code);
        final value = switch (op) {
          'write' => Uint8List(960),
          'pause' => true,
          'resume' => false,
          _ => null,
        };
        worker.handle((4, op == 'resume' ? 'pause' : op, generation, value));
        final reply = messages.whereType<Reply>().single;
        final events = messages.whereType<AudioPlatformEvent>().toList();
        final ok = code == 0
            ? reply == (4, null) &&
                  (op == 'end'
                      ? events.single.state == AudioState.completed
                      : worker.current?.generation == generation)
            : reply.$1 == 4 &&
                  reply.$2?.code == error &&
                  events.single.state == AudioState.failed &&
                  events.single.error?.code == error &&
                  messages.first == events.single &&
                  worker.current == null;
        if (!ok) failures++;
        stdout.writeln(
          '${ok ? "PASS" : "FAIL"} pending $op reason=$code reply=$reply',
        );
        if (worker.current != null) {
          worker.handle((5, 'stop', generation, null));
        }
      }
    }
    final small = AudioStreamConfig(
      input: PcmInput(sampleRate: 48000, channels: 1),
      buffers: AudioBufferLimits(
        inputCapacityBytes: 9600,
        maxWriteBytes: 9600,
        decodedCapacity: const Duration(milliseconds: 100),
        startupWatermark: Duration.zero,
        resumeWatermark: Duration.zero,
      ),
    );
    for (final (code, error) in reasons) {
      generation++;
      messages.clear();
      worker.handle((1, 'open', generation, small));
      for (var id = 2; id <= 4; id++) {
        worker.handle((id, 'write', generation, Uint8List(9600)));
      }
      if (worker.pending?.$1 != 4) throw StateError('Expected backpressure');
      messages.clear();
      // 失效时驱动尚未归还任何块，阻塞写入也必须收到首因。
      if (code != 0) {
        change(code);
      } else {
        returnBlocks(5, 0);
      }
      worker.pump();
      final reply = messages.whereType<Reply>().single;
      if (reply.$1 != 4 ||
          (reply.$2?.code ?? '') != error ||
          worker.pending != null ||
          (worker.current == null) != (code != 0)) {
        throw StateError('Invalid refill reply $reply');
      }
      if (worker.current != null) worker.handle((5, 'stop', generation, null));
      stdout.writeln('PASS refill reason=$code');
    }
    // 创建设备期间已收到原生失效，open 应直接失败且不发布流事件。
    for (final (code, error) in reasons.where((r) => r.$1 != 0)) {
      final opening = Worker(
        messages.add,
        (input) {
          final output = session.open(input);
          change(code);
          return output;
        },
        watch: session.watch,
        checkRoute: session.checkRoute,
      );
      messages.clear();
      opening.handle((1, 'open', ++generation, small));
      final reply = messages.single;
      if (reply is! Reply ||
          reply.$2?.code != error ||
          opening.current != null) {
        throw StateError('Invalid open reply $reply');
      }
      stdout.writeln('PASS opening reason=$code');
    }
    if (failures > 0) throw StateError('$failures pending command failures');
  } finally {
    worker.close();
  }
}
