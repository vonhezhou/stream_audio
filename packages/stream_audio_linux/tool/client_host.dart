// 仅供 example 的私有空输出测试使用，生产注册入口保持不变。
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:io';

import 'package:stream_audio_desktop/stream_audio_desktop.dart';
import 'package:stream_audio_linux/src/pulse_output.dart';
import 'package:stream_audio_platform_interface/audio_models.dart';

import 'client_queue.dart' as probe;

final class ClientHost extends DesktopAudio {
  ClientHost(
    String directory,
    AudioBufferLimits limits,
    SendPort events, {
    int? switchOnOpen,
    bool native = false,
  }) : super('linux', (client) {
         probe.lib = DynamicLibrary.open('$directory/client.dylib');
         final session = PulseSession();
         var opens = 0;

         runWorker(
           client,
           (input) {
             final sink = native
                 ? session.open(input)
                 : probe.openOutput(input, limits, session.open);
             events.send({
               'rate': sink is probe.Converter ? 44100 : input.sampleRate,
             });
             if (sink is probe.Converter) {
               if (Platform.environment['CLIENT_CAPTURE'] == '1') {
                 final pcm = BytesBuilder();
                 sink.onSubmit = pcm.add;
                 sink.onFinish = (remaining, tail) =>
                     events.send({'pending': remaining, 'tail': tail});
                 sink.onClose = () => events.send(pcm.takeBytes());
               }
               final edge = int.tryParse(
                 Platform.environment['CLIENT_STALL_FRAMES'] ?? '',
               );
               if (edge != null && opens == 1) {
                 sink.afterSubmit = () {
                   if (sink.submitted != edge) return;
                   sink.afterSubmit = null;
                   events.send({'stalledAt': sink.emitted});
                   sleep(const Duration(milliseconds: 160));
                 };
               }
               sink.onRestore = (source, target) =>
                   events.send({'warmup': source, 'discard': target});
               sink.onFreeze = (source, target) {
                 events.send({'source': source, 'target': target});
               };
             }
             return sink;
           },
           (onError) {
             if (++opens == switchOnOpen) {
               final env = Platform.environment;
               if (env['PULSE_SINK'] != 'converted' ||
                   env['PULSE_SERVER'] !=
                       'unix:${env['PULSE_RUNTIME_PATH']}/native') {
                 throw StateError('Expected private server');
               }
               final changed = Process.runSync('pactl', [
                 'set-default-sink',
                 'replacement',
               ]);
               if (changed.exitCode != 0) {
                 throw StateError(changed.stderr.toString());
               }
             }
             return session.watch(onError);
           },
         );
       }, () => true);
}
