part of 'player.dart';

const _cancelled = AudioException('cancelled', 'Sequence input cancelled');

/// Ordered byte streams. Owns its player. The next input can stage up to
/// inputCapacityBytes in addition to the active native stream's budget.
/// Compatible s16le streams share one output when the device supports markers.
final class AudioSequence {
  AudioSequence._(
    this._player,
    this.buffers,
    bool? prefetchThirdPcm,
    this._prefetchDecoderAfterPcm,
  ) : _adaptivePcm = buffers.maxPcmSegments == null && prefetchThirdPcm == null,
      _pcmSlots = prefetchThirdPcm == true
          ? (buffers.maxPcmSegments ?? 3).clamp(3, 6)
          : buffers.maxPcmSegments ?? (prefetchThirdPcm == false ? 2 : 6) {
    _player._onDisconnect = _disconnect;
  }

  /// The output connection can no longer accept streams. Dispose this sequence
  /// and create a new one for future requests. A route change alone is recoverable.
  bool get needsRecreation => _player._broken;

  void _disconnect(AudioException error) {
    _wakeSlot();
    // 尚未解出首块时没有物理流，不能只等待 native.done。
    final result = AudioResult(AudioOutcome.failed, error: error);
    for (final item in _items.toList().reversed) {
      if (item._pcm case final run?) {
        run.finish(result);
      } else {
        item._finish(result);
      }
    }
  }

  /// Omit [prefetchThirdPcm] for adaptive lookahead. Passing false retains
  /// the old two-slot default. Passing true permits a third PCM stream only on
  /// outputs with at least three boundary slots. For short raw PCM sequences,
  /// [AudioBufferLimits.maxPcmSegments] can request a deeper queue.
  /// Decoder capacity stays at two.
  /// [prefetchDecoderAfterPcm] allows one independently decoded input after
  /// two sealed raw PCM streams on such outputs. Its first decoded block
  /// determines whether it joins the output or waits for a fresh one.
  static Future<AudioSequence> create({
    AudioBufferLimits? buffers,
    bool? prefetchThirdPcm,
    bool prefetchDecoderAfterPcm = false,
  }) async => AudioSequence._(
    await StreamAudioPlayer.create(),
    buffers ?? AudioBufferLimits(),
    prefetchThirdPcm,
    prefetchDecoderAfterPcm,
  );

  final AudioBufferLimits buffers;
  final bool _adaptivePcm;
  final int _pcmSlots;
  final bool _prefetchDecoderAfterPcm;
  final StreamAudioPlayer _player;
  final _items = <SequenceStream>[];
  // 逻辑请求已结束时，原生创建或销毁仍可能在途。两者都占用解码名额。
  int _decoders = 0;
  Completer<void>? _idle;
  Object? _releaseError;
  Future<void>? _disposing;

  void _wakeSlot() {
    final slot = _slot;
    if (slot != null && !slot.isCompleted) slot.complete();
  }

  void _released() {
    _decoders--;
    if (_decoders == 0) _idle?.complete();
    _wakeSlot();
  }

  Future<void> _release(Future<void> Function() release) async {
    try {
      await release();
    } catch (error) {
      _releaseError ??= error;
    } finally {
      _released();
    }
  }

  bool _paused = false, _disposed = false, _running = false;
  Completer<void>? _slot;
  int _epoch = 0;
  bool _clearing = false;
  Future<void>? _stopping;
  SequenceStream? get currentStream => _items.firstOrNull;

  /// Whether another matching short PCM request can be synthesized now.
  /// No reservation is made. Fixed limits and paused outputs give no hint.
  bool canPrefetchPcm(PcmInput input) =>
      _adaptivePcm &&
      !_paused &&
      !_clearing &&
      !_disposed &&
      !needsRecreation &&
      _slot == null &&
      _items.length >= 2 &&
      !_full(input, false);

  bool _full(ByteAudioInput input, bool decode) {
    if (_items.length < 2) return false;
    // 新额度只给同格式裸 PCM。解码器仍最多接在两段 PCM 后。
    if (decode) {
      if (!_prefetchDecoderAfterPcm || _items.length >= 3) return true;
    } else if (input is! PcmInput || _items.length >= _pcmSlots) {
      return true;
    }
    final run = currentStream?._pcm;
    return run == null ||
        run.device is! PcmBoundaryCapacity ||
        (run.device as PcmBoundaryCapacity).maxPendingPcmBoundaries <=
            _items.length ||
        _items.any((s) => s.input is! PcmInput || s._pcm != run) ||
        // 仅允许预解码。等首块带回真实格式，仍由 _schedule 判定能否合流。
        (decode ? !run.acceptingNext : !run.canJoin(input)) ||
        (!decode && _adaptivePcm && !run.needsLookahead);
  }

  /// One serial producer. Matching short PCM streams adapt between two and
  /// six slots. Other inputs retain one stream of lookahead by default.
  Future<SequenceStream> openStream(ByteAudioInput input) async {
    if (_disposed) throw _cancelled;
    if (_slot != null || (_items.isNotEmpty && !_items.last._closed)) {
      throw const AudioException('busy', 'Close the previous input first');
    }
    final factory = _player._connection;
    final decode =
        input is! PcmInput &&
        factory is SequenceDecoderFactory &&
        (factory as SequenceDecoderFactory).supportsDecoding;
    final epoch = _epoch;
    while (_clearing || _full(input, decode) || (decode && _decoders >= 2)) {
      _player._check();
      final slot = _slot = Completer<void>();
      try {
        await slot.future;
      } finally {
        _slot = null;
      }
      if (epoch != _epoch) {
        // 取消了还在等解码名额的后继，已渲染的尾段无需再等恢复水位。
        if (!_clearing) currentStream?._pcm?.resolvePendingDrain();
        throw _cancelled;
      }
    }
    if (_disposed) throw _cancelled;
    _player._check();
    final item = SequenceStream._(this, input);
    _items.add(item);
    if (decode) {
      _decoders++;
      final opening = item._opening = Completer<void>();
      unawaited(item._openDecoder(factory as SequenceDecoderFactory));
      await opening.future;
    } else {
      item._format = input;
      _schedule();
    }
    return item;
  }

  // 后一解码器可以提前准备首块。前一段所有 PCM 已确认后才能写入同一设备。
  void _schedule() {
    if (_items.isEmpty || _disposed || _clearing || needsRecreation) return;
    // 冻结重开可能保留多段，必须先接回首个尚未恢复的流。
    final next = _items.firstWhere(
      (item) => item._pcm == null,
      orElse: () => _items.last,
    );
    final format = next._format;
    final run = currentStream?._pcm;
    if (run != null &&
        next._pcm == null &&
        format != null &&
        run.canJoin(format)) {
      run.attach(next);
      unawaited(
        _prime(next, run.native, run).catchError((Object e) {
          if (next._pcm == run) run.native._fail(_asAudioError(e));
        }),
      );
    }
    run?.resolvePendingDrain();
    if (!_running && currentStream?._format != null) unawaited(_run());
  }

  Future<void> _prime(
    SequenceStream item,
    AudioStream native,
    _PcmRun? run,
  ) async {
    // 写入回执可能先于终态进入微任务队列。继续提交或封口前复核当前代。
    bool inactive() =>
        native._terminal || item._done.isCompleted || item._native != native;

    if (inactive()) return;
    final data = item._staged.takeBytes();
    for (var i = 0; i < data.length; i += buffers.maxWriteBytes) {
      final end = (i + buffers.maxWriteBytes).clamp(0, data.length);
      final batch = Uint8List.sublistView(data, i, end);
      // send 会同步登记在途批次。撤销前段时还需接回尚未登记的尾部。
      item._unsent = end < data.length
          ? Uint8List.sublistView(data, end)
          : null;
      await (run?.send(item, batch) ?? native.write(batch));
      if (inactive()) return;
    }
    while (item._replay > 0) {
      final count = item._replay.clamp(1, 65536);
      item._replay -= count;
      await run!.sendDecoded(item, count);
      if (inactive()) return;
    }
    if (item._outputClosed) {
      // 旧代的封口调用可能仍在等待。新代确认边界前不能把恢复写入当作封口成功。
      await (run?.seal(item) ?? native.endInput());
      if (inactive()) return;
    }
    item._ready.complete();
  }

  void cancelPendingOpen() {
    if (_slot != null && _items.isEmpty) _paused = false;
    _epoch++;
    _wakeSlot();
    final item = _items.lastOrNull;
    if (item != null && item._opening != null) {
      item._finish(const AudioResult(AudioOutcome.stopped));
    }
  }

  // 重新开流失败时，后续保留段可能还没接入新输出。不能把旧端点的
  // 剩余音频当成一次新请求，也不能误伤在冻结后才排队的独立请求。
  void _rejectFailedRecovery(SequenceStream item, AudioResult result) {
    final previous = item._resumePcm?.$1;
    // 重开会消耗冻结时的转换相位。输出失败后不能为同次冻结的
    // 剩余段单独重开。主动撤销当前请求仍允许保留其他请求。
    if (previous == null ||
        result.outcome != AudioOutcome.failed ||
        (result.error?.code == 'cancelled' && item._stopping != null)) {
      return;
    }
    for (final retained in _items.toList()) {
      if (retained._resumePcm?.$1 == previous && retained._pcm == null) {
        retained._finish(result);
      }
    }
  }

  Future<void> _run() async {
    _running = true;
    try {
      while (currentStream?._format != null && !_disposed) {
        final item = _items.first;
        _PcmRun? run;
        try {
          final native = await _player._start(
            AudioStreamConfig(
              input: item._format!,
              buffers: buffers,
              startPaused: _paused,
            ),
            resumePcm: item._resumePcm,
            onOpening: (stream) {
              // 等待上一代停止期间也可能取消。打开回执前只允许停止该代，
              // 不提前暴露快照、暂停控制或写入能力。
              if (item._done.isCompleted) throw _cancelled;
              item._openingOutput = stream;
            },
          );
          if (item._done.isCompleted) {
            item._openingOutput = null;
            await native.stop();
            continue;
          }
          item._native = native;
          final input = item._format;
          final device = _player._connection;
          if (input is PcmInput && device is PcmSequenceConnection) {
            run = _PcmRun(this, native, device as PcmSequenceConnection, input);
            run.attach(item);
          }
          final sub = native.snapshots.listen(run?.update ?? item._publish);
          try {
            // 开流后补发的控制也可能等待平台回执。首写前串行追到最新意图，
            // 避免外部控制与内部补发同时操作这一代。
            while (!native._terminal && _paused != native._paused) {
              await (_paused ? native.pause() : native.resume());
            }
            item._openingOutput = null;
            await _prime(item, native, run);
            final result = await native.done;
            _rejectFailedRecovery(item, result);
            if (run != null) {
              run.finish(result);
              continue;
            }
            item._publish(native.snapshot);
            item._finish(result);
          } finally {
            await sub.cancel();
          }
        } catch (error) {
          item._openingOutput = null;
          final result = AudioResult(
            AudioOutcome.failed,
            error: _asAudioError(error),
          );
          _rejectFailedRecovery(item, result);
          if (run != null) {
            run.finish(result);
          } else {
            item._finish(result);
          }
        }
      }
    } finally {
      _running = false;
    }
  }

  Future<void> pause() => _control(true);

  Future<void> resume() => _control(false);

  Future<void> _control(bool paused) async {
    final item = currentStream;
    // 冻结游标可能已由设备采样。此时续播旧代会使保留段从过早的位置重放。
    // 新输出在打开时读取最新意图，打开回执到达时还会复核一次。
    final run = item?._pcm;
    final deferred = item?._openingOutput != null || run?.rebuilding == true;
    final native = deferred ? null : item?._native;
    // 被拒绝的控制不能改变快照或下一代输出的启动状态。
    native?._checkControl();
    _paused = paused;
    if (native == null) return;
    try {
      await (paused ? native.pause() : native.resume());
      if (!paused) run?.drainIfExpired();
    } on AudioException catch (error) {
      // 保留段已移交时，旧输出 stop 只取消旧代回执，序列控制意图仍有效。
      if (run?.handedOff != true ||
          native.snapshot.state != AudioState.stopped ||
          error.code != 'cancelled') {
        rethrow;
      }
    }
  }

  Future<void> stop() {
    _clearing = true;
    cancelPendingOpen();
    return _stopping ??= _clear();
  }

  Future<void> _clear() async {
    try {
      await Future.wait(_items.toList().reversed.map((item) => item.stop()));
    } finally {
      _clearing = false;
      _paused = false;
      _stopping = null;
      _wakeSlot();
    }
  }

  Future<void> dispose() => _disposing ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    try {
      await stop();
    } finally {
      try {
        if (_decoders != 0) await (_idle = Completer<void>()).future;
        if (_releaseError != null) throw _releaseError!;
      } finally {
        await _player.dispose();
      }
    }
  }
}

/// An independent decoder generation in an AudioSequence.
final class SequenceStream {
  SequenceStream._(this._owner, this.input);
  final AudioSequence _owner;
  final ByteAudioInput input;
  ByteAudioInput? _format;
  StreamAudioPlayer? _decoder;
  AudioStream? _encoded;
  int _replay = 0;
  bool _outputClosed = false;
  bool _decoderJoinTurnPassed = false;

  Completer<void>? _opening;

  Future<void> _openDecoder(SequenceDecoderFactory factory) async {
    SequenceDecoder? connection;
    try {
      connection = await factory.createDecoder(_receive);
      if (_done.isCompleted) {
        // 取消已经通知生产者，迟到的连接只需释放，不再启动解码。
        await _owner._release(connection.dispose);
        return;
      }
      final decoder = _decoder = StreamAudioPlayer._(connection);
      final stream = _encoded = await decoder.start(
        AudioStreamConfig(input: input, buffers: _owner.buffers),
      );
      if (_done.isCompleted) return;
      unawaited(_decoded(stream));
      _opening!.complete();
      _opening = null;
    } catch (error) {
      if (connection == null) {
        _owner._released();
      } else if (_decoder == null) {
        // 连接已创建但事件订阅失败，仍须等原生释放完成才能归还名额。
        unawaited(_owner._release(connection.dispose));
      }
      _finish(AudioResult(AudioOutcome.failed, error: _asAudioError(error)));
    }
  }

  Future<void> _receive(PcmInput format, int count) async {
    if (_done.isCompleted) throw _cancelled;
    final previous = _format;
    if (previous == null) {
      _format = format;
      _owner._schedule();
    } else if (previous is! PcmInput ||
        previous.sampleRate != format.sampleRate ||
        previous.channels != format.channels) {
      throw const AudioException(
        'unsupportedFormat',
        'Decoder changed PCM format',
      );
    }
    if (!_ready.isCompleted) await _ready.future;
    if (_done.isCompleted) throw _cancelled;
    await _pcm!.sendDecoded(this, count);
  }

  Future<void> _decoded(AudioStream stream) async {
    final result = await stream.done;
    if (_done.isCompleted || _stopping != null) return;
    try {
      if (result.outcome != AudioOutcome.completed) {
        final run = _pcm;
        if (run == null) {
          _finish(result);
          await _openingOutput?.stop();
        } else {
          await run.remove(this, result);
        }
        return;
      }
      _outputClosed = true;
      if (_format == null) {
        // 空文件没有设备边界，也要保持完成顺序。
        while (_owner.currentStream != this) {
          final head = _owner.currentStream!;
          head._pcm?.resolvePendingDrain();
          await head.done;
          if (_done.isCompleted) return;
        }
        _publish(
          const AudioSnapshot(state: AudioState.completed, inputClosed: true),
        );
        _finish(result);
      } else if (_ready.isCompleted) {
        await _pcm!.seal(this);
      }
    } catch (error) {
      _finish(AudioResult(AudioOutcome.failed, error: _asAudioError(error)));
    }
  }

  final _staged = BytesBuilder();
  Uint8List? _unsent;
  var _ready = Completer<void>();
  _PcmRun? _pcm;
  (int, int, bool)? _resumePcm;
  int _start = 0, _prefix = 0;
  int? _boundary;
  AudioSnapshot? _snapshot;
  final _done = Completer<AudioResult>();
  final _events = StreamController<AudioSnapshot>.broadcast();
  AudioStream? _openingOutput;
  AudioStream? _native;
  bool _closed = false, _writing = false;
  Future<AudioResult> get done => _done.future;
  Stream<AudioSnapshot> get snapshots => _events.stream;
  AudioSnapshot? get snapshot {
    if (_done.isCompleted) return _snapshot;
    final run = _pcm;
    if (run == null) return _native?.snapshot ?? _snapshot;
    if (_owner.currentStream != this) return null;
    return run.project(this, run.native.snapshot);
  }

  void _publish(AudioSnapshot value) {
    if (!_done.isCompleted && !identical(value, _snapshot)) {
      _snapshot = value;
      _events.add(value);
    }
  }

  Future<void> write(Uint8List bytes) async {
    if (_closed) throw const AudioException('inputClosed', 'Input closed');
    if (_writing) throw const AudioException('busy', 'Await previous write');
    if (bytes.length > _owner.buffers.maxWriteBytes) {
      throw const AudioException('inputTooLarge', 'Split input');
    }
    if (bytes.isEmpty) return;
    if (_encoded case final stream?) {
      _writing = true;
      try {
        await stream.write(bytes);
      } finally {
        _writing = false;
      }
      return;
    }
    if (_native == null &&
        _owner.currentStream != this &&
        _staged.length + bytes.length <= _owner.buffers.inputCapacityBytes) {
      _staged.add(bytes);
      return;
    }
    _writing = true;
    try {
      if (!_ready.isCompleted) {
        bytes = Uint8List.fromList(bytes);
        await _ready.future;
      }
      if (_done.isCompleted) throw (await done).error ?? _cancelled;
      await (_pcm?.send(this, bytes) ?? _native!.write(bytes));
    } finally {
      _writing = false;
    }
  }

  Future<void> endInput() async {
    if (_writing) throw const AudioException('busy', 'Await previous write');
    if (_closed) return;
    _closed = true;
    if (_encoded case final stream?) {
      await stream.endInput();
      // 独立解码通常还要播放多块。把生产者续写的机会放在输入确认后，
      // 避免最后一次前瞻通知到达时再消耗一轮设备余量。
      Timer.run(() => _decoderJoinTurnPassed = true);
      return;
    }
    _outputClosed = true;
    if (_ready.isCompleted) await (_pcm?.seal(this) ?? _native!.endInput());
  }

  Future<void>? _stopping;
  Future<void> stop() => _stopping ??= _stop();
  Future<void> _stop() async {
    if (_done.isCompleted) return;
    final run = _pcm;
    if (run != null) {
      await run.remove(this, const AudioResult(AudioOutcome.stopped));
      return;
    }
    _finish(const AudioResult(AudioOutcome.stopped));
    await (_openingOutput ?? _native)?.stop();
  }

  void _finish(AudioResult result, {Duration? frozenPosition}) {
    if (_done.isCompleted) return;
    _closed = true;
    // 本地拒绝残帧、撤销或排队时停止都可能没有原生终态。
    // 关闭事件流前发布一次逻辑终态，不让共享设备后续进度覆盖它。
    if (result.outcome != AudioOutcome.completed) {
      final state = result.outcome == AudioOutcome.failed
          ? AudioState.failed
          : AudioState.stopped;
      if (_snapshot?.state != state) {
        _publish(
          AudioSnapshot(
            state: state,
            inputClosed: true,
            position:
                frozenPosition ??
                snapshot?.position ??
                _snapshot?.position ??
                Duration.zero,
            error: result.error,
          ),
        );
      }
    }
    _staged.clear();
    _unsent = null;
    if (_pcm != null) {
      _native = null;
      _pcm = null;
    }
    _owner._items.remove(this);
    _owner.currentStream?._pcm?.resolvePendingDrain();
    if (_decoder case final decoder?) {
      // 输出失效时先唤醒被背压阻塞的写入和封口，否则 dispose 会把原因覆盖为取消。
      if (result.outcome == AudioOutcome.failed) {
        _encoded?._finish(AudioOutcome.failed, result.error);
      }
      unawaited(_owner._release(decoder.dispose));
    }
    _opening?.completeError(result.error ?? _cancelled);
    _opening = null;
    if (!_owner._running) _owner._schedule();
    // 旧输出失效可能同时移除所有已接入的段，等待名额的后继仍属于暂停会话。
    if (_owner._items.isEmpty && _owner._slot == null) _owner._paused = false;
    _owner._wakeSlot();
    if (!_ready.isCompleted) _ready.complete();
    _done.complete(result);
    unawaited(_events.close());
  }
}
