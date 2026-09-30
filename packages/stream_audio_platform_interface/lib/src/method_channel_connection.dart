import 'dart:async';

import 'package:flutter/services.dart';

import 'models.dart';
import 'capabilities.dart';
import 'platform.dart';
import 'native_data.dart';

final class MethodChannelStreamAudioPlatform extends StreamAudioPlatform {
  MethodChannelStreamAudioPlatform({
    this.useNativeData = !const bool.fromEnvironment(
      'STREAM_AUDIO_CHANNEL_DATA',
    ),
  });
  final bool useNativeData;
  static const _channel = MethodChannel('dev.streamaudio/control');
  @override
  Future<AudioCapabilities> capabilities() async =>
      AudioCapabilities.fromMessage(
        await _invoke('capabilities', {'protocol': 1}),
      );

  @override
  Future<AudioConnection> create() async {
    final reply = await _invoke('create', {
      'protocol': 1,
      'nativeData': useNativeData,
    });
    final id = reply is Map ? reply['playerId'] : reply;
    final owner = reply is Map ? reply['dataOwner'] : null;
    if (id is! int ||
        id < 1 ||
        (reply is Map && (owner is! int || owner < 1))) {
      throw const AudioException('protocol', 'Invalid native player ID');
    }
    _ChannelConnection? connection;
    try {
      connection = _ChannelConnection(
        id,
        owner is int ? NativeAudioData(owner) : null,
      );
      await connection.connect();
      return connection;
    } catch (_) {
      if (connection != null) {
        await connection.dispose();
      } else {
        await _invoke('dispose', {'playerId': id});
      }
      rethrow;
    }
  }

  static Future<Object?> _invoke(
    String method,
    Map<String, Object> args,
  ) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } on PlatformException catch (error) {
      throw AudioException(
        error.code,
        error.message ?? 'Native operation failed',
      );
    } on MissingPluginException {
      throw const AudioException(
        'unsupportedPlatform',
        'Native stream_audio plugin is unavailable',
      );
    }
  }
}

final class _ChannelConnection extends AudioConnection {
  _ChannelConnection(this.id, this._data);
  final int id;
  final NativeAudioData? _data;
  @override
  bool get copiesInputSynchronously => _data != null;
  final _events = StreamController<AudioPlatformEvent>.broadcast();
  final _ready = Completer<void>();
  StreamSubscription<dynamic>? _subscription;
  Future<void>? _disposing;

  Future<void> connect() async {
    _subscription = EventChannel('dev.streamaudio/events/$id')
        .receiveBroadcastStream()
        .listen(
          (dynamic value) {
            try {
              if (value is! Map || value['playerId'] != id) {
                throw const FormatException('Invalid player event');
              }
              if (value['type'] == 'ready') {
                if (!_ready.isCompleted) _ready.complete();
                return;
              }
              if (value['type'] != 'snapshot') {
                throw const FormatException('Unknown event type');
              }
              final generation = value['generation'];
              final position = value['positionUs'];
              final buffered = value['bufferedUs'];
              if (generation is! int ||
                  generation < 1 ||
                  position is! int ||
                  position < 0 ||
                  buffered is! int ||
                  buffered < 0) {
                throw const FormatException('Invalid event counters');
              }
              final state = AudioState.values.byName(value['state'] as String);
              final code = value['errorCode'];
              final message = value['errorMessage'];
              if (state == AudioState.failed &&
                  (code is! String || message is! String)) {
                throw const FormatException('Missing failure information');
              }
              _events.add(
                AudioPlatformEvent(
                  generation: generation,
                  state: state,
                  position: Duration(microseconds: position),
                  buffered: Duration(microseconds: buffered),
                  error: state == AudioState.failed
                      ? AudioException(code as String, message as String)
                      : null,
                ),
              );
            } catch (_) {
              _onError(
                const AudioException('protocol', 'Malformed native event'),
              );
            }
          },
          onError: (Object error) {
            _onError(AudioException('backendDisconnected', error.toString()));
          },
          onDone: () {
            _onError(
              const AudioException(
                'backendDisconnected',
                'Native event stream closed',
              ),
            );
          },
        );
    await _ready.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        throw const AudioException(
          'backendDisconnected',
          'Native event subscription timed out',
        );
      },
    );
  }

  void _onError(AudioException error) {
    if (!_ready.isCompleted) {
      _ready.completeError(error);
    } else if (!_events.isClosed && _disposing == null) {
      _events.addError(error);
    }
  }

  @override
  Stream<AudioPlatformEvent> get events => _events.stream;
  Future<void> _call(
    String name, [
    int? generation,
    Map<String, Object> extra = const {},
  ]) async {
    await MethodChannelStreamAudioPlatform._invoke(name, {
      'playerId': id,
      'generation': ?generation,
      ...extra,
    });
  }

  @override
  Future<void> open(int generation, AudioStreamConfig config) =>
      _call('open', generation, {'config': config.toMessage()});
  @override
  Future<void> write(int generation, Uint8List bytes) => _data == null
      ? _call('write', generation, {'bytes': bytes})
      : _writeNative(generation, [bytes], packets: false);
  @override
  Future<void> writePackets(int generation, List<Uint8List> packets) =>
      _data == null
      ? _call('writePackets', generation, {'packets': packets})
      : _writeNative(generation, packets, packets: true);

  Future<void> _writeNative(
    int generation,
    List<Uint8List> chunks, {
    required bool packets,
  }) async {
    final data = _data!;
    final token = data.publish(chunks);
    try {
      await _call('writeNative', generation, {
        'token': token,
        if (packets)
          'lengths': chunks
              .map((chunk) => chunk.length)
              .toList(growable: false),
      });
    } finally {
      // Safe after take, stop, detach or a later write: tickets never repeat.
      data.drop(token);
    }
  }

  @override
  Future<void> pause(int generation) => _call('pause', generation);
  @override
  Future<void> resume(int generation) => _call('resume', generation);
  @override
  Future<void> endInput(int generation) => _call('endInput', generation);
  @override
  Future<void> stop(int generation) => _call('stop', generation);
  @override
  Future<void> dispose() => _disposing ??= _dispose();
  Future<void> _dispose() async {
    try {
      await _subscription?.cancel();
    } finally {
      try {
        await _call('dispose');
      } finally {
        unawaited(_events.close());
      }
    }
  }
}
