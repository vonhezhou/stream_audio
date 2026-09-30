import 'dart:async';

import 'package:flutter/services.dart';

import 'models.dart';
import 'capabilities.dart';
import 'platform.dart';

final class MethodChannelStreamAudioPlatform extends StreamAudioPlatform {
  static const _channel = MethodChannel('dev.streamaudio/control');
  @override
  Future<AudioCapabilities> capabilities() async =>
      AudioCapabilities.fromMessage(
        await _invoke('capabilities', {'protocol': 1}),
      );

  @override
  Future<AudioConnection> create() async {
    final reply = await _invoke('create', {'protocol': 1});
    if (reply is! int || reply < 1) {
      throw const AudioException('protocol', 'Invalid native player ID');
    }
    final connection = _ChannelConnection(reply);
    try {
      await connection.connect();
      return connection;
    } catch (_) {
      await connection.dispose();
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
  _ChannelConnection(this.id);
  final int id;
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
  Future<void> write(int generation, Uint8List bytes) =>
      _call('write', generation, {'bytes': bytes});
  @override
  Future<void> writePackets(int generation, List<Uint8List> packets) =>
      _call('writePackets', generation, {'packets': packets});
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
