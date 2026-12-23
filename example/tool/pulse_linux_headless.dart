// flutter_tester 没有桌面应用的插件注册器，仅在 Linux 私有服务测试中使用。
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart' show setUpAll, tearDownAll;

import 'package:stream_audio_linux/stream_audio_linux.dart';

import 'pulse_wave_test.dart' as suite;

void main() {
  if (!Platform.isLinux) throw UnsupportedError('Expected a Linux test engine');
  stdout.writeln('Linux flutter_tester: ${Platform.version}');
  StreamAudioLinux.registerWith();
  // flutter_tester 在没有活动端口和微任务时可能提前退出，资源读取仍在等待引擎回复。
  late final ReceivePort lifetime;
  setUpAll(() {
    lifetime = ReceivePort();
  });
  tearDownAll(() => lifetime.close());
  suite.main();
}
