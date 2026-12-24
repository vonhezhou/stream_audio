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
  Future<AudioConnection> create() => _create();

  Future<_ChannelConnection> _create({bool decoder = false}) async {
    final reply = await _invoke('create', {
      'protocol': 1,
      'nativeData': useNativeData,
      if (decoder) 'reuseDecoderEvents': true else 'reusePlayerEvents': true,
    });
    final id = reply is Map ? reply['playerId'] : reply;
    if (id is! int || id < 1) {
      throw const AudioException('protocol', 'Invalid native player ID');
    }
    _ChannelConnection? connection;
    try {
      // 正整数 ID 表示原生实例已分配。后续协商失败也必须归还该实例。
      final owner = reply is Map ? reply['dataOwner'] : null;
      final slot = reply is Map ? reply['decoderSlot'] : null;
      final playerSlot = reply is Map ? reply['playerSlot'] : null;
      if (playerSlot != null &&
          (decoder || playerSlot is! int || playerSlot < 0)) {
        throw const AudioException('protocol', 'Invalid player slot');
      }
      if (slot != null && (!decoder || slot is! int || slot < 0)) {
        throw const AudioException('protocol', 'Invalid decoder slot');
      }
      if (reply is Map &&
          (owner != null ||
              (slot == null && playerSlot == null) ||
              useNativeData) &&
          (owner is! int || owner < 1)) {
        throw const AudioException('protocol', 'Invalid native data owner');
      }
      connection = _ChannelConnection(
        id,
        owner is int ? NativeAudioData(owner) : null,
        slot != null
            ? 'decoder/$slot'
            : playerSlot != null
            ? 'player/$playerSlot'
            : null,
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

final class _ChannelConnection extends AudioConnection
    implements SequenceDecoderFactory, SequenceDecoder, PcmBoundaryCapacity {
  _ChannelConnection? _target;
  DecodedBlock? _receive;
  int? _decoderGeneration;
  bool _receiving = false;

  void _invalidateDecoder() {
    _decoderGeneration = null;
    _receiving = false;
  }

  @override
  bool supportsDecoding = false;

  @override
  Future<SequenceDecoder> createDecoder(DecodedBlock receive) async {
    final child = await MethodChannelStreamAudioPlatform(
      useNativeData: _data != null,
    )._create(decoder: true);
    child._target = this;
    child._receive = receive;
    return child;
  }

  @override
  Future<void> submit(int outputGeneration, int offset, int length) =>
      _target!._call('writeDecoded', outputGeneration, {
        'source': id,
        'offset': offset,
        'length': length,
      });

  Future<void> _block(int generation, PcmInput format, int count) async {
    _receiving = true;
    try {
      await _receive!(format, count);
      if (_decoderGeneration != generation) return;
      // 原生收到确认即可交付下一块，事件可能早于方法返回。
      _receiving = false;
      await _call('acceptDecoded', generation);
    } catch (e) {
      if (_decoderGeneration == generation) {
        _onError(
          e is AudioException
              ? e
              : AudioException('nativeFailure', e.toString()),
        );
      }
    }
  }

  _ChannelConnection(this.id, this._data, this._slot);
  final String? _slot;
  final int id;
  final NativeAudioData? _data;
  @override
  bool get copiesInputSynchronously => _data != null;
  final _events = StreamController<AudioPlatformEvent>.broadcast();
  final _ready = Completer<void>();
  int _boundaryCapacity = 0;
  @override
  int get maxPendingPcmBoundaries => _boundaryCapacity;

  StreamSubscription<dynamic>? _subscription;
  Future<void>? _disposing;

  Future<void> connect() async {
    // Flutter 的 ChannelBuffers 保留已取消订阅的名称。仅复用通道名，
    // 每个播放器和独立解码器仍有新的 playerId 和独立原生状态。
    final name = _slot ?? 'events/$id';
    _subscription = EventChannel('dev.streamaudio/$name')
        .receiveBroadcastStream()
        .listen(
          (dynamic value) {
            try {
              if (_slot != null &&
                  value is Map &&
                  value['playerId'] is int &&
                  (value['playerId'] as int) > 0 &&
                  (value['playerId'] as int) < id) {
                return;
              }
              if (value is! Map || value['playerId'] != id) {
                throw const FormatException('Invalid player event');
              }
              if (value['type'] == 'ready') {
                if (!_ready.isCompleted) {
                  if (value['pcmMarkers'] == true) {
                    // 旧插件只声明支持标记。额外名额必须由当前连接明确协商。
                    final capacity = value['maxPendingPcmBoundaries'];
                    _boundaryCapacity = capacity is int && capacity >= 3
                        ? capacity.clamp(3, 6)
                        : 2;
                    supportsDecoding = value['sequenceDecoder'] == true;
                  }
                  _ready.complete();
                }
                return;
              }
              if (value['type'] == 'decoded' && _receive != null) {
                final generation = value['generation'] as int;
                if (generation != _decoderGeneration) return;
                if (_receiving) {
                  throw const FormatException('Overlapping decoded blocks');
                }
                final format = PcmInput(
                  sampleRate: value['rate'] as int,
                  channels: value['channels'] as int,
                );
                final count = value['length'] as int;
                if (count < 1 ||
                    count > 65536 ||
                    count % format.bytesPerFrame != 0) {
                  throw const FormatException('Invalid decoder block');
                }
                unawaited(_block(generation, format, count));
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
              if (generation == _decoderGeneration &&
                  (state == AudioState.completed ||
                      state == AudioState.failed ||
                      state == AudioState.stopped)) {
                _invalidateDecoder();
              }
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
    _invalidateDecoder();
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
  Future<void> open(int generation, AudioStreamConfig config) async {
    if (_receive != null) {
      _decoderGeneration = generation;
      _receiving = false;
    }
    try {
      await _call('open', generation, {
        'config': {
          ...config.toMessage(),
          if (_receive != null) 'decodeOnly': true,
        },
      });
    } catch (_) {
      if (_decoderGeneration == generation) _invalidateDecoder();
      rethrow;
    }
  }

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
  Future<bool> markPcm(int generation) async {
    if (maxPendingPcmBoundaries == 0) return false;
    final reply = await MethodChannelStreamAudioPlatform._invoke('markPcm', {
      'playerId': id,
      'generation': generation,
    });
    return reply != false;
  }

  @override
  Future<int> freezePcm(int generation) async {
    final cursor = await MethodChannelStreamAudioPlatform._invoke('freezePcm', {
      'playerId': id,
      'generation': generation,
    });
    if (cursor is! int || cursor < 0) {
      throw const AudioException('protocol', 'Invalid PCM cursor');
    }
    return cursor;
  }

  @override
  Future<void> endInput(int generation) => _call('endInput', generation);
  @override
  Future<void> stop(int generation) {
    if (generation == _decoderGeneration) _invalidateDecoder();
    return _call('stop', generation);
  }

  @override
  Future<void> dispose() => _disposing ??= _dispose();
  Future<void> _dispose() async {
    _invalidateDecoder();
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
