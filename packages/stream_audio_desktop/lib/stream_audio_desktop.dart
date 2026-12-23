import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import 'src/decoder.dart';
import 'src/opus.dart';
import 'src/playback.dart';
import 'src/worker.dart';
export 'worker.dart';

abstract class DesktopAudio extends StreamAudioPlatform {
  DesktopAudio(this.platform, this.entry, this.available);
  final String platform;
  final void Function(SendPort) entry;
  final bool Function() available;
  @override
  Future<AudioCapabilities> capabilities() async {
    final (mask, opus, output) = await Isolate.run(_probe);
    final mp3 = mask & 1 != 0;
    final aac = mask & 2 != 0;
    return AudioCapabilities(
      platform: platform,
      osVersion: Platform.operatingSystemVersion,
      inputs: output
          ? [
              'pcm',
              if (mp3) 'mp3',
              if (aac) ...['adts', 'aacPackets'],
              if (opus) ...['oggOpus', 'opusPackets'],
            ]
          : [],
      softwareDecoders: [if (opus && platform == 'windows') 'opus'],
      systemDecoders: [
        if (mp3) 'mp3',
        if (aac) 'aac',
        if (opus && platform == 'linux') 'opus',
      ],
    );
  }

  (int, bool, bool) _probe() => (codecs(), opusAvailable(), available());
  @override
  Future<AudioConnection> create() async {
    final connection = _Connection();
    await connection.start(entry);
    return connection;
  }
}

final class _Connection extends AudioConnection
    implements
        SequenceDecoderFactory,
        SequenceDecoder,
        PcmBoundaryCapacity,
        PcmResumeConnection {
  @override
  int get maxPendingPcmBoundaries => Playback.maxBoundaries;

  _Connection([this._parent, this._key = 0, this._receive]);
  final _Connection? _parent;
  final int _key;
  final DecodedBlock? _receive;
  final _children = <int, _Connection>{};
  int _nextKey = 0;
  @override
  bool get supportsDecoding => true;
  @override
  Future<SequenceDecoder> createDecoder(DecodedBlock receive) async {
    if (_unavailable case final error?) throw error;
    final key = ++_nextKey;
    return _children[key] = _Connection(this, key, receive);
  }

  @override
  Future<void> submit(int outputGeneration, int offset, int length) {
    if (_unavailable case final error?) return Future.error(error);
    return _parent!._call('writeDecoded', outputGeneration, (
      _key,
      offset,
      length,
    ));
  }

  int? _decoderGeneration;

  Future<void> _block(int generation, PcmInput format, int count) async {
    if (_decoderGeneration != generation || _unavailable != null) return;
    try {
      await _receive!(format, count);
      // 接收回调可能跨过停止和重开。只有原代可释放其在途块。
      if (_decoderGeneration == generation && _unavailable == null) {
        _send((0, 'acceptDecoded', generation, null));
      }
    } catch (error) {
      if (_decoderGeneration == generation && _unavailable == null) {
        _events.addError(audioError(error));
      }
    }
  }

  final _events = StreamController<AudioPlatformEvent>.broadcast();
  final _requests = <int, Completer<int>>{};
  late final _inbox = ReceivePort();
  late final SendPort _worker;
  int _id = 0;
  bool _closed = false;
  bool _broken = false;
  Future<void>? _disposing;

  Future<void> start(void Function(SendPort) entry) async {
    final ready = Completer<void>();
    _inbox.listen((message) {
      if (message is SendPort) {
        _worker = message;
        ready.complete();
      } else {
        if (message == null && !ready.isCompleted) {
          ready.completeError(
            const AudioException(
              'backendDisconnected',
              'Desktop worker exited',
            ),
          );
        }
        _dispatch(message);
      }
    });
    try {
      await Isolate.spawn(entry, _inbox.sendPort, onExit: _inbox.sendPort);
      await ready.future;
    } catch (_) {
      _inbox.close();
      rethrow;
    }
  }

  void _dispatch(Object? message) {
    switch (message) {
      case ('decoder', int key, Object data):
        _children[key]?._dispatch(data);
      case (int generation, PcmInput format, int count):
        unawaited(_block(generation, format, count));
      case ('acceptFailed', int generation, AudioException error):
        if (_decoderGeneration == generation && _unavailable == null) {
          _events.addError(error);
        }
      case AudioException error:
        _broken = true;
        _events.addError(error);
      case AudioPlatformEvent event:
        if (_decoderGeneration == event.generation &&
            (event.state == AudioState.completed ||
                event.state == AudioState.failed ||
                event.state == AudioState.stopped)) {
          _decoderGeneration = null;
        }
        if (event.connectionLost) _broken = true;
        _events.add(event);
      case (int id, int cursor):
        _requests.remove(id)!.complete(cursor);
      case Reply reply:
        final c = _requests.remove(reply.$1)!;
        if (reply.$2 == null) {
          c.complete(0);
        } else {
          c.completeError(reply.$2!);
        }
      case null:
        const error = AudioException(
          'backendDisconnected',
          'Desktop worker exited',
        );
        _closed = true;
        for (final child in _children.values) {
          child._dispatch(null);
        }
        _children.clear();
        for (final c in _requests.values) {
          c.completeError(error);
        }
        _requests.clear();
        if (_parent == null) _inbox.close();
        unawaited(_events.close());
    }
  }

  AudioException? get _unavailable {
    if (_disposing != null) {
      return const AudioException('disposed', 'Player closed');
    }
    if (_closed) {
      return const AudioException(
        'backendDisconnected',
        'Desktop worker exited',
      );
    }
    if (_broken) {
      return const AudioException(
        'backendDisconnected',
        'Desktop output cleanup failed',
      );
    }
    return _parent?._unavailable;
  }

  Future<int> _call(String method, int generation, [Object? value]) {
    // 清理失败时 isolate 仍存在，保留父子连接的释放通道。
    if (_unavailable case final error? when method != 'dispose') {
      return Future.error(error);
    }
    final c = Completer<int>();
    _requests[++_id] = c;
    _send((_id, method, generation, value));
    return c.future;
  }

  void _send(Request command) {
    if (_parent case final parent?) {
      parent._worker.send((0, 'decoder', _key, command));
    } else {
      _worker.send(command);
    }
  }

  @override
  Stream<AudioPlatformEvent> get events => _events.stream;
  @override
  Future<void> open(int generation, AudioStreamConfig config) {
    if (_receive == null) return _call('open', generation, config);
    return _openDecoder(generation, config);
  }

  Future<void> _openDecoder(int generation, AudioStreamConfig config) async {
    if (_decoderGeneration != null) {
      throw const AudioException('busy', 'Previous decoder active');
    }
    _decoderGeneration = generation;
    try {
      await _call('open', generation, config);
    } catch (_) {
      if (_decoderGeneration == generation) _decoderGeneration = null;
      rethrow;
    }
  }

  @override
  Future<void> openResumed(
    int generation,
    AudioStreamConfig config,
    int previousGeneration,
    int frozenFrames, {
    bool continueItem = true,
  }) => _call('open', generation, (
    config,
    previousGeneration,
    frozenFrames,
    continueItem,
  ));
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
  Future<bool> markPcm(int generation) async {
    await _call('markPcm', generation);
    return true;
  }

  @override
  Future<int> freezePcm(int generation) => _call('freezePcm', generation);
  @override
  Future<void> endInput(int generation) => _call('end', generation);
  @override
  Future<void> stop(int generation) {
    if (_decoderGeneration == generation) _decoderGeneration = null;
    return _call('stop', generation);
  }

  @override
  Future<void> dispose() => _disposing ??= _closed
      ? Future.value()
      : (_parent?._disposing ?? _close());

  Future<void> _close() async {
    try {
      await _call('dispose', 0);
    } finally {
      if (_parent case final parent?) {
        parent._children.remove(_key);
        _closed = true;
        unawaited(_events.close());
      }
    }
  }
}
