import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'src/decoder.dart';
import 'src/opus.dart';
import 'src/wave_out.dart';
import 'src/worker.dart';

final class StreamAudioWindows extends StreamAudioPlatform {
  static void registerWith() {
    StreamAudioPlatform.instance = StreamAudioWindows();
  }

  @override
  Future<AudioCapabilities> capabilities() async {
    final (mask, opus) = await Isolate.run(() => (codecs(), opusAvailable()));
    final mp3 = mask & 1 != 0;
    final aac = mask & 2 != 0;
    return AudioCapabilities(
      platform: 'windows',
      osVersion: Platform.operatingSystemVersion,
      inputs: WaveOut.available
          ? [
              'pcm',
              if (mp3) 'mp3',
              if (aac) ...['adts', 'aacPackets'],
              if (opus) ...['oggOpus', 'opusPackets'],
            ]
          : [],
      softwareDecoders: [if (opus) 'opus'],
      systemDecoders: [if (mp3) 'mp3', if (aac) 'aac'],
    );
  }

  @override
  Future<AudioConnection> create() async {
    final connection = _Connection();
    await connection.start();
    return connection;
  }
}

final class _Connection extends AudioConnection {
  final _events = StreamController<AudioPlatformEvent>.broadcast();
  final _requests = <int, Completer<void>>{};
  final _inbox = ReceivePort();
  late final SendPort _worker;
  int _id = 0;
  bool _closed = false;
  Future<void>? _disposing;

  Future<void> start() async {
    final ready = Completer<void>();
    _inbox.listen((message) {
      switch (message) {
        case SendPort port:
          _worker = port;
          ready.complete();
        case AudioPlatformEvent event:
          _events.add(event);
        case Reply reply:
          final c = _requests.remove(reply.$1)!;
          if (reply.$2 == null) {
            c.complete();
          } else {
            c.completeError(reply.$2!);
          }
        case null:
          const error = AudioException(
            'backendDisconnected',
            'Windows worker exited',
          );
          _closed = true;
          if (!ready.isCompleted) ready.completeError(error);
          for (final c in _requests.values) {
            c.completeError(error);
          }
          _requests.clear();
          _inbox.close();
          unawaited(_events.close());
      }
    });
    try {
      await Isolate.spawn(runWorker, _inbox.sendPort, onExit: _inbox.sendPort);
      await ready.future;
    } catch (_) {
      _inbox.close();
      rethrow;
    }
  }

  Future<void> _call(String method, int generation, [Object? value]) {
    if (_closed || _disposing != null) {
      return Future.error(const AudioException('disposed', 'Player closed'));
    }
    final c = Completer<void>();
    _requests[++_id] = c;
    _worker.send((_id, method, generation, value));
    return c.future;
  }

  @override
  Stream<AudioPlatformEvent> get events => _events.stream;
  @override
  Future<void> open(int generation, AudioStreamConfig config) =>
      _call('open', generation, config);
  @override
  bool get copiesInputSynchronously => true;
  @override
  Future<void> write(int generation, Uint8List bytes) =>
      _call('write', generation, Payload(bytes));
  @override
  Future<void> writePackets(int generation, List<Uint8List> packets) =>
      _call('write', generation, Payload.packets(packets));
  @override
  Future<void> pause(int generation) => _call('pause', generation, true);
  @override
  Future<void> resume(int generation) => _call('pause', generation, false);
  @override
  Future<void> endInput(int generation) => _call('end', generation);
  @override
  Future<void> stop(int generation) => _call('stop', generation);
  @override
  Future<void> dispose() =>
      _disposing ??= _closed ? Future.value() : _call('dispose', 0);
}
