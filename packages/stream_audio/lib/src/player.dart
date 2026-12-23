import 'dart:async';
import 'dart:typed_data';

import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

part 'sequence.dart';
part 'pcm_run.dart';

/// One native player, with at most one active stream. Always await dispose.
final class StreamAudioPlayer {
  StreamAudioPlayer._(this._connection) {
    _subscription = _connection.events.listen(
      (event) {
        final stream = _active;
        if (stream != null && event.generation == stream._generation) {
          stream._event(event);
        }
        // 先保存本代最后游标，再同步唤醒等待名额的请求。
        if (event.connectionLost) {
          _disconnect(
            event.error ??
                const AudioException(
                  'backendDisconnected',
                  'Output disconnected',
                ),
          );
        }
      },
      onError: (Object error) {
        _disconnect(_asAudioError(error));
      },
      onDone: () {
        if (!_disposed) {
          _disconnect(
            const AudioException(
              'backendDisconnected',
              'Platform event stream closed',
            ),
          );
        }
      },
    );
  }

  /// Reports implemented input routes and OS decoder availability separately.
  /// Does not allocate a player or activate the audio session.
  static Future<AudioCapabilities> capabilities() =>
      StreamAudioPlatform.instance.capabilities();

  static Future<StreamAudioPlayer> create() async {
    final connection = await StreamAudioPlatform.instance.create();
    try {
      return StreamAudioPlayer._(connection);
    } catch (_) {
      try {
        await connection.dispose();
      } catch (_) {
        // 订阅失败时还没有可交付的播放器，保留首次错误。
      }
      rethrow;
    }
  }

  final AudioConnection _connection;
  late final StreamSubscription<AudioPlatformEvent> _subscription;
  AudioStream? _active;
  int _generation = 0;
  bool _starting = false;
  bool _disposed = false;
  bool _broken = false;
  Future<void>? _disposing;

  void Function(AudioException)? _onDisconnect;

  void _disconnect(AudioException error) {
    if (_disposed || _broken) return;
    _broken = true;
    _active?._finish(AudioOutcome.failed, error);
    _onDisconnect?.call(error);
  }

  void _check() {
    if (_disposed) {
      throw const AudioException('disposed', 'Player has been disposed');
    }
    if (_broken) {
      throw const AudioException(
        'backendDisconnected',
        'Recreate the player after a transport failure',
      );
    }
  }

  Future<AudioStream> start(AudioStreamConfig config) => _start(config);

  Future<AudioStream> _start(
    AudioStreamConfig config, {
    void Function(AudioStream)? onOpening,
    (int, int, bool)? resumePcm,
  }) async {
    _check();
    if (_starting || (_active != null && !_active!._terminal)) {
      throw const AudioException('busy', 'A stream is already active');
    }
    _starting = true;
    try {
      // Never reuse the native player before stop has invalidated old work.
      await _active?._stopping;
      _check();
      final stream = AudioStream._(this, ++_generation, config);
      _active = stream;
      try {
        onOpening?.call(stream);
        await stream._untilTerminal(
          resumePcm != null && _connection is PcmResumeConnection
              ? (_connection as PcmResumeConnection).openResumed(
                  stream._generation,
                  config,
                  resumePcm.$1,
                  resumePcm.$2,
                  continueItem: resumePcm.$3,
                )
              : _connection.open(stream._generation, config),
        );
        _check();
        if (stream._terminal) {
          throw stream.snapshot.error ??
              const AudioException('cancelled', 'Stream ended while opening');
        }
        return stream;
      } catch (error) {
        stream._finish(AudioOutcome.failed, _asAudioError(error));
        _check();
        rethrow;
      }
    } finally {
      _starting = false;
    }
  }

  Future<void> dispose() => _disposing ??= _dispose();
  Future<void> _dispose() async {
    _disposed = true;
    _active?._finish(AudioOutcome.stopped);
    try {
      await _connection.dispose();
    } finally {
      await _subscription.cancel();
    }
  }
}

/// A single immutable stream generation. Keep this handle for writes and done;
/// an old handle can never control a newer stream on the same player.
final class AudioStream {
  AudioStream._(this._player, this._generation, this.config)
    : _paused = config.startPaused,
      _snapshot = AudioSnapshot(
        state: config.startPaused ? AudioState.paused : AudioState.buffering,
        inputClosed: false,
      );
  final StreamAudioPlayer _player;
  final int _generation;
  final AudioStreamConfig config;
  final _updates = StreamController<AudioSnapshot>.broadcast();
  final _done = Completer<AudioResult>();
  final _waiters = <Completer<void>, bool>{};
  AudioSnapshot _snapshot;
  int? _pcmInputNeededAtBytes;
  bool _terminal = false;
  bool _closed = false;
  bool _paused;
  bool _writing = false;
  bool _controlling = false;
  int _eventRevision = 0;
  Future<void>? _ending;
  Future<void>? _stopping;

  AudioSnapshot get snapshot => _snapshot;
  Stream<AudioSnapshot> get snapshots => _updates.stream;

  /// Resolves exactly once; failures are values so an unobserved done cannot
  /// create an unhandled asynchronous exception. Operation failures still throw.
  Future<AudioResult> get done => _done.future;

  void _checkActive() {
    _player._check();
    if (_terminal) {
      throw const AudioException('inputClosed', 'Stream has ended');
    }
  }

  void _checkWrite() {
    _checkActive();
    if (_closed) {
      throw const AudioException('inputClosed', 'Input has been closed');
    }
    if (_writing) {
      throw const AudioException(
        'busy',
        'Await the previous write before writing again',
      );
    }
  }

  /// Copies bytes before returning its Future. The caller may immediately reuse
  /// its input. Completion means accepted by native, not rendered. Empty writes
  /// are no-ops. Oversized or concurrent writes are rejected without buffering.
  Future<void> write(Uint8List bytes) {
    _checkWrite();
    if (config.input is! ByteAudioInput) {
      throw const AudioException(
        'invalidInput',
        'Use writePackets for packet input',
      );
    }
    _checkSize(bytes.length);
    if (bytes.isEmpty) return Future.value();
    final owned = _player._connection.copiesInputSynchronously
        ? bytes
        : Uint8List.fromList(bytes);
    _writing = true;
    return _write(() => _player._connection.write(_generation, owned));
  }

  /// Every element is one complete encoded packet. Packet boundaries survive
  /// transport. An empty list is a no-op; empty packets are invalid.
  Future<void> writePackets(List<Uint8List> packets) {
    _checkWrite();
    if (config.input is! PacketAudioInput) {
      throw const AudioException('invalidInput', 'Use write for byte streams');
    }
    if (packets.length > config.buffers.maxPacketsPerWrite) {
      throw const AudioException('inputTooLarge', 'Too many packets');
    }
    var length = 0;
    for (final packet in packets) {
      if (packet.isEmpty) {
        throw const AudioException('invalidInput', 'Empty AAC packet');
      }
      length += packet.length;
      _checkSize(length);
    }
    if (packets.isEmpty) return Future.value();
    final owned = _player._connection.copiesInputSynchronously
        ? packets
        : packets.map(Uint8List.fromList).toList(growable: false);
    _writing = true;
    return _write(() => _player._connection.writePackets(_generation, owned));
  }

  void _checkSize(int length) {
    if (length > config.buffers.maxWriteBytes) {
      throw const AudioException('inputTooLarge', 'Split input before writing');
    }
  }

  Future<void> _write(Future<void> Function() send) async {
    try {
      await _untilTerminal(send());
    } catch (error) {
      _fail(_asAudioError(error));
      rethrow;
    } finally {
      _writing = false;
    }
  }

  Future<void> _untilTerminal(
    Future<void> operation, {
    bool allowCompletion = false,
  }) async {
    final waiter = Completer<void>();
    _waiters[waiter] = allowCompletion;
    if (_terminal) _settleWaiter(waiter, allowCompletion);
    try {
      await Future.any([operation, waiter.future]);
    } finally {
      _waiters.remove(waiter);
    }
  }

  void _settleWaiter(Completer<void> waiter, bool allowCompletion) {
    if (allowCompletion && _snapshot.state == AudioState.completed) {
      waiter.complete();
    } else {
      waiter.completeError(
        _snapshot.error ??
            const AudioException(
              'cancelled',
              'Stream ended before the operation completed',
            ),
      );
    }
  }

  Future<void> pause() => _control(true);
  Future<void> resume() => _control(false);
  void _checkControl() {
    _checkActive();
    if (_controlling) {
      throw const AudioException('busy', 'Await the previous pause/resume');
    }
  }

  Future<void> _control(bool paused) async {
    _checkControl();
    if (_paused == paused) return;
    _controlling = true;
    // Set intent before awaiting native so a queued playing event cannot
    // override user pause. Only native confirms active playing after resume.
    _paused = paused;
    final revision = _eventRevision;
    try {
      await _untilTerminal(
        paused
            ? _player._connection.pause(_generation)
            : _player._connection.resume(_generation),
      );
      if (!_terminal && (paused || revision == _eventRevision)) {
        _publish(paused ? AudioState.paused : AudioState.buffering);
      }
    } catch (error) {
      _fail(_asAudioError(error));
      rethrow;
    } finally {
      _controlling = false;
    }
  }

  /// Closes input without resuming a paused stream. Await the last write first.
  /// The Future acknowledges EOF; [done] waits for native drain. Native must
  /// reject truncated frames, and play short tails below startup watermarks.
  Future<void> endInput() {
    if (_ending != null) return _ending!;
    _checkActive();
    if (_writing) {
      throw const AudioException(
        'busy',
        'Await the last write before endInput',
      );
    }
    _closed = true;
    _publish(_snapshot.state);
    return _ending = _endInput();
  }

  Future<void> _endInput() async {
    try {
      // EOF may legitimately generate completed before its acknowledgement.
      await _untilTerminal(
        _player._connection.endInput(_generation),
        allowCompletion: true,
      );
    } catch (error) {
      _fail(_asAudioError(error));
      rethrow;
    }
  }

  Future<void> stop() {
    if (_stopping != null) return _stopping!;
    if (_terminal) return Future.value();
    _finish(AudioOutcome.stopped);
    return _stopping = _stop();
  }

  Future<void> _stop() async {
    try {
      await _player._connection.stop(_generation);
    } catch (error) {
      _player._disconnect(_asAudioError(error));
      rethrow;
    }
  }

  void _event(AudioPlatformEvent event) {
    if (_terminal) return;
    _eventRevision++;
    _pcmInputNeededAtBytes = event.pcmInputNeededAtBytes;
    switch (event.state) {
      case AudioState.completed:
        if (!_closed) {
          _player._disconnect(
            const AudioException('protocol', 'Completed before endInput'),
          );
        } else {
          _finish(AudioOutcome.completed, null, event);
        }
      case AudioState.stopped:
        _finish(AudioOutcome.stopped, null, event);
      case AudioState.failed:
        _finish(
          AudioOutcome.failed,
          event.error ??
              const AudioException('nativeFailure', 'Native playback failed'),
          event,
        );
      default:
        _publish(_paused ? AudioState.paused : event.state, event: event);
    }
  }

  void _publish(
    AudioState state, {
    AudioPlatformEvent? event,
    AudioException? error,
  }) {
    _snapshot = AudioSnapshot(
      state: state,
      inputClosed: _closed,
      position: event?.position ?? _snapshot.position,
      buffered: _terminal
          ? Duration.zero
          : event?.buffered ?? _snapshot.buffered,
      error: error,
    );
    if (!_updates.isClosed) _updates.add(_snapshot);
  }

  void _fail(AudioException error) {
    if (_terminal) return;
    _finish(AudioOutcome.failed, error);
    _stopping = _stop();
    // Observe cleanup failures even if the application never starts another stream.
    // start still awaits the original future and cannot reuse failed native state.
    unawaited(_stopping!.catchError((Object _) {}));
  }

  void _finish(
    AudioOutcome outcome, [
    AudioException? error,
    AudioPlatformEvent? event,
  ]) {
    if (_terminal) return;
    _terminal = true;
    _closed = true;
    // 失败或停止时可能带有比节流进度更新的游标，也可能省略位置并返回零。
    if (outcome != AudioOutcome.completed &&
        event != null &&
        event.position < _snapshot.position) {
      event = null;
    }
    _publish(
      switch (outcome) {
        AudioOutcome.completed => AudioState.completed,
        AudioOutcome.stopped => AudioState.stopped,
        AudioOutcome.failed => AudioState.failed,
      },
      error: error,
      event: event,
    );
    for (final entry in _waiters.entries) {
      _settleWaiter(entry.key, entry.value);
    }
    _done.complete(AudioResult(outcome, error: error));
    unawaited(_updates.close());
  }
}

AudioException _asAudioError(Object error) => error is AudioException
    ? error
    : AudioException('nativeFailure', error.toString());
