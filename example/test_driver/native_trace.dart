import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Optional macOS native profiling. Instrumented timings are attribution data,
/// never silently mixed into uninstrumented performance comparisons.
class NativeTrace {
  NativeTrace._(this.process, this.path, this.log, this.output, this.errors);
  final Process process;
  final String path;
  final IOSink log;
  final Future<void> output;
  final Future<void> errors;

  static Future<NativeTrace?> start(int pid, int index) async {
    final directory = Platform.environment['PERF_NATIVE_TRACE_DIR'];
    if (directory == null) return null;
    if (!Platform.isMacOS) throw StateError('xctrace requires a macOS host');
    final root = Directory(directory).absolute;
    await root.create(recursive: true);
    final path = '${root.path}/case-$index.trace';
    if (await Directory(path).exists()) {
      throw StateError('Trace already exists: $path');
    }
    final template =
        Platform.environment['PERF_NATIVE_TEMPLATE'] ?? 'Time Profiler';
    if (!['Time Profiler', 'Allocations'].contains(template)) {
      throw ArgumentError('Unsupported native template: $template');
    }
    final log = File('${root.path}/case-$index.log').openWrite();
    final process = await Process.start('/usr/bin/xcrun', [
      'xctrace',
      'record',
      '--template',
      template,
      if (template == 'Allocations') ...['--instrument', 'Time Profiler'],
      '--attach',
      '$pid',
      '--time-limit',
      '60s',
      '--output',
      path,
    ]);
    final ready = Completer<void>();
    Future<void> consume(Stream<List<int>> bytes) async {
      await for (final line
          in bytes.transform(utf8.decoder).transform(const LineSplitter())) {
        log.writeln(line);
        stdout.writeln('NATIVE TRACE $line');
        if ((line.contains('Recording started') ||
                line.contains('Ctrl-C to stop the recording')) &&
            !ready.isCompleted) {
          ready.complete();
        }
      }
    }

    final output = consume(process.stdout);
    final errors = consume(process.stderr);
    unawaited(
      process.exitCode.then((code) {
        if (!ready.isCompleted) {
          ready.completeError(
            StateError('xctrace exited before recording: $code'),
          );
        }
      }),
    );
    final trace = NativeTrace._(process, path, log, output, errors);
    try {
      await ready.future.timeout(const Duration(seconds: 45));
      return trace;
    } catch (_) {
      await trace.stop();
      rethrow;
    }
  }

  Future<Map<String, Object>> stop() async {
    process.kill(ProcessSignal.sigint);
    final code = await process.exitCode.timeout(const Duration(seconds: 45));
    await Future.wait([output, errors]);
    await log.close();
    if (code != 0) throw StateError('xctrace failed ($code): $path');
    return {'path': path, 'exitCode': code};
  }
}
