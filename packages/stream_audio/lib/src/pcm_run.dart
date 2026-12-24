part of 'player.dart';

/// One physical PCM generation. Absolute offsets are bytes, times are derived
/// from whole frames only, so rounding never accumulates between requests.
final class _PcmRun {
  _PcmRun(this.owner, this.native, this.device, this.input);
  // 纯压缩序列只用原生恢复窗口，首次收到裸 PCM 再分配 Dart 缓冲。
  late final history = Uint8List(
    owner.buffers.inputCapacityBytes +
        owner.buffers.maxWriteBytes +
        (1 +
                owner.buffers.decodedCapacity.inMicroseconds *
                    input.sampleRate ~/
                    1000000) *
            input.bytesPerFrame,
  );
  final AudioSequence owner;
  final AudioStream native;
  final PcmSequenceConnection device;
  final PcmInput input;
  // 只保存可撤销窗口。暂停后以设备游标裁剪，不用节流过的 UI 时间估计撤销位置。
  int written = 0;
  bool draining = false;
  Timer? _pendingDrain;
  SequenceStream? _promoted;

  void _drain() {
    _pendingDrain?.cancel();
    _pendingDrain = null;
    if (draining || rebuilding || native._terminal || members.isEmpty) return;
    draining = true;
    unawaited(
      native.endInput().catchError((Object error) {
        native._fail(_asAudioError(error));
      }),
    );
  }

  void drainIfExpired() {
    // 暂停时不封住仍可接入的输出。保留到期的计时器，后继接入会清除它，
    // 恢复时若仍未接入就立即排空，不重新计算等待期限。
    if (!owner._paused && _pendingDrain?.isActive == false) _drain();
  }

  void resolvePendingDrain() {
    if (_pendingDrain == null) return;
    final next = owner._items.last;
    // 队首完成时先移除旧段，再唤醒等待名额的后继。此时队尾仍属于本代，
    // 不能据此认定没有后继。沿用原等待期限，取消名额后会重新检查。
    if (next._pcm == this && owner._slot != null) return;
    if (next._pcm == this || next._format != null || next._outputClosed) {
      _drain();
    }
  }

  bool rebuilding = false;
  bool handedOff = false;
  Iterable<SequenceStream> get members =>
      owner._items.where((s) => s._pcm == this);
  int get frame => input.bytesPerFrame;
  Duration time(int bytes) =>
      Duration(microseconds: bytes ~/ frame * 1000000 ~/ input.sampleRate);
  int bytes(Duration time) =>
      ((time.inMicroseconds * input.sampleRate + 999999) ~/ 1000000) * frame;

  // 仅在封口且同代时检查。当前段可能随时结束，余量只计其后的完整帧。
  // 长段仍有充足时间时不抢先请求。每次跨段重新准入，避免依赖节流的 UI 进度。
  bool get needsLookahead {
    final end = members.first._boundary;
    if (end == null) return false;
    final targetFrames = (input.sampleRate * 60 + 999) ~/ 1000;
    return (written - end) ~/ frame < targetFrames &&
        (end - bytes(native.snapshot.position)) ~/ frame < targetFrames;
  }

  bool get acceptingNext =>
      members.last._boundary != null &&
      !draining &&
      !rebuilding &&
      !native._terminal;

  bool canJoin(ByteAudioInput next) =>
      acceptingNext &&
      next is PcmInput &&
      next.sampleRate == input.sampleRate &&
      next.channels == input.channels;

  void attach(SequenceStream item) {
    final pending = _pendingDrain;
    pending?.cancel();
    _pendingDrain = null;
    item._pcm = this;
    item._native = native;
    item._start = written;
    item._boundary = null;
    if (pending != null) update(native.snapshot);
  }

  Future<void> send(SequenceStream item, Uint8List data) async {
    // 压缩段占用绝对偏移，但其恢复数据由原生解码窗口持有。
    final start = written % history.length;
    final first = data.length.clamp(0, history.length - start);
    history.setRange(start, start + first, data);
    history.setRange(0, data.length - first, data, first);
    written += data.length;
    // 冻结后到达的批次只登记到恢复窗口，不能再提交给旧设备。
    if (rebuilding) return _awaitReplacement(item);
    try {
      await native.write(data);
    } catch (_) {
      if (item._pcm == this) rethrow;
    }
    // 在途写入已包含在恢复窗口中。旧输出先确认时也要等重交，才能放行下一批。
    if (rebuilding || item._pcm != this) await _awaitReplacement(item);
  }

  Future<void> sendDecoded(SequenceStream item, int count) async {
    final source = item._decoder!._connection as SequenceDecoder;
    final offset = item._prefix + written - item._start;
    written += count;
    if (rebuilding) return _awaitReplacement(item);
    try {
      await native._untilTerminal(
        source.submit(native._generation, offset, count),
      );
    } catch (error) {
      if (item._pcm == this) {
        native._fail(_asAudioError(error));
        rethrow;
      }
    }
    if (rebuilding || item._pcm != this) await _awaitReplacement(item);
  }

  // 重开就绪和流终止都会解除等待。写入与封口都必须保留新代的失败或取消。
  Future<void> _awaitReplacement(SequenceStream item) async {
    // 游标返回后才会为保留段重置就绪信号。旧代先结束，才能读取正确的信号。
    if (rebuilding && item._pcm == this) await native.done;
    await item._ready.future;
    if (!item._done.isCompleted) return;
    // 标记回执到达时可能已经播到段末，并同步切换到后继流。
    final result = await item.done;
    if (result.outcome != AudioOutcome.completed) {
      throw result.error ?? _cancelled;
    }
  }

  Future<void> seal(SequenceStream item) async {
    if ((written - item._start) % frame != 0) {
      const error = AudioException('truncatedInput', 'Incomplete PCM frame');
      await remove(item, const AudioResult(AudioOutcome.failed, error: error));
      throw error;
    }
    var canContinue = true;
    if (!rebuilding && written > item._start) {
      try {
        await native._untilTerminal(
          device.markPcm(native._generation).then<void>((value) {
            canContinue = value;
          }),
        );
      } catch (error) {
        if (item._pcm != this) {
          await _awaitReplacement(item);
          return;
        }
        native._fail(_asAudioError(error));
        rethrow;
      }
    }
    if (item._pcm == this) item._boundary = written;
    if (rebuilding) {
      // 旧标记可能先于冻结游标返回。保留已播放的段界，但须等移交结果才能确认封口。
      await _awaitReplacement(item);
      return;
    }
    if (item._pcm != this) return;
    if (!canContinue) {
      draining = true;
      await native.endInput();
      return;
    }
    owner._schedule();
    // 恢复段重建边界后再检查后继能否接入。
    if (owner._pcmSlots > 2 || owner._prefetchDecoderAfterPcm) {
      owner._wakeSlot();
    }
    update(native.snapshot, sealing: true);
  }

  // 同步读取控制确认后的最新设备快照，避免广播尚未分发时仍显示旧状态。
  AudioSnapshot project(SequenceStream current, AudioSnapshot value) {
    final cursor = bytes(value.position);
    final end = current._boundary;
    final consumed = cursor.clamp(current._start, end ?? written);
    final queued = (cursor + bytes(value.buffered)).clamp(
      consumed,
      end ?? written,
    );
    return AudioSnapshot(
      state: owner._paused
          ? AudioState.paused
          : current._closed &&
                (value.state == AudioState.playing ||
                    value.state == AudioState.buffering)
          ? AudioState.draining
          : value.state,
      inputClosed: current._closed,
      position: time(current._prefix + consumed - current._start),
      buffered: time(queued - consumed),
    );
  }

  void update(
    AudioSnapshot value, {
    bool sealing = false,
    bool deferred = false,
  }) {
    if (rebuilding || native._terminal) return;
    final cursor = bytes(value.position);
    var crossed = false;
    while (true) {
      // 同一次进度只查一次当前代的首尾。跨段完成会移除队首，下一轮重新查找。
      SequenceStream? current, tail;
      for (final item in owner._items) {
        if (item._pcm != this) continue;
        current ??= item;
        tail = item;
      }
      if (current == null || tail == null) return;
      final end = current._boundary;
      final reached = end != null && cursor >= end;
      if (reached && current != tail) {
        complete(current);
        crossed = true;
        continue;
      }
      // 前段的终态快照与下一条设备进度异步分发。仅保护本轮已封口的
      // 后继，期间若再跨过它的段末，仍给订阅者一次续写机会。
      if (crossed && !reached && end != null) {
        _promoted = current;
        Timer.run(() {
          if (_promoted == current) _promoted = null;
        });
      }
      current._publish(project(current, value));
      // 转换器可能还保留多个短段。只允许当前代最后一个已封口的
      // 绝对边界请求排空。迟到的前段通知不能封住已经接入的后继。
      final needsInput =
          native._pcmInputNeededAtBytes == written &&
          tail._boundary == written &&
          !owner._paused;
      if ((reached || needsInput) && !draining) {
        // 后继已排队但首块还在解码时，最多等待一个恢复水位时长。
        // 不让慢输入无限阻塞前段 done，也不延迟没有后继的正常 EOF。
        final next = owner._items.last;
        if ((next != tail && next._format == null && !next._outputClosed) ||
            (next == tail && owner._slot != null)) {
          _pendingDrain ??= Timer(
            owner.buffers.resumeWatermark,
            drainIfExpired,
          );
        } else if (next == tail &&
            // 前瞻通知与段界回执可能乱序。两者到齐后，独立解码只需
            // 检查输入确认后的续写机会，无需在封口时重复等待。
            ((sealing && !needsInput) ||
                crossed ||
                _pendingDrain != null ||
                (!deferred &&
                    (_promoted == tail ||
                        (needsInput && !tail._decoderJoinTurnPassed))))) {
          // 前段 done 可能经过订阅转发才触发下一次开流。让本轮微任务跑完，
          // 重复进度不能抢先封口，也不能重置等待期限。
          _pendingDrain ??= Timer(Duration.zero, () {
            _pendingDrain = null;
            update(native.snapshot, deferred: true);
          });
        } else {
          _drain();
        }
      }
      break;
    }
  }

  void complete(SequenceStream current) {
    current._publish(
      AudioSnapshot(
        state: AudioState.completed,
        inputClosed: true,
        position: time(current._prefix + current._boundary! - current._start),
      ),
    );
    current._finish(const AudioResult(AudioOutcome.completed));
  }

  void finish(AudioResult result) {
    _pendingDrain?.cancel();
    for (final item in members.toList()) {
      if (result.outcome == AudioOutcome.completed && item._boundary != null) {
        complete(item);
      } else {
        item._finish(result);
      }
    }
  }

  final _alsoRemoving = <SequenceStream, AudioResult>{};

  Future<void> remove(SequenceStream item, AudioResult result) async {
    final retained = members.where((s) => s != item).toList();
    if (rebuilding &&
        !owner._clearing &&
        retained.length > _alsoRemoving.length + 1) {
      // 仍有保留段时共享本次冻结。全部撤销则直接停止设备，不等游标。
      _alsoRemoving[item] = result;
      await item.done;
      return;
    }
    if (retained.isEmpty || owner._clearing || rebuilding) {
      // 整队停止先确定所有共享段的终态，否则设备同步报错会把前段改判为失败。
      if (owner._clearing && result.outcome == AudioOutcome.stopped) {
        finish(result);
      } else {
        item._finish(result);
      }
      await native.stop();
      return;
    }
    if (item._start == written && item != members.first) {
      item._finish(result);
      update(native.snapshot);
      return;
    }
    Duration? frozenPosition;
    // 冻结期间仍可能收到一批新输入，设备游标只能覆盖命令发出前的帧。
    final submittedFrames = written ~/ frame;
    rebuilding = true;
    try {
      // 输出失效后不再等待旧游标，也不能向新一代重放旧缓冲。
      late final int frozenFrames;
      await native._untilTerminal(
        device.freezePcm(native._generation).then<void>((frames) {
          frozenFrames = frames;
        }),
      );
      // 游标回复可能先进入微任务队列，恢复前仍须核对同步到达的终态。
      native._checkActive();
      if (retained.every((s) => s._done.isCompleted)) return;
      // 先按帧检查，避免异常的大游标乘以帧宽后溢出。已报告的进度不能重放。
      if (frozenFrames < 0 ||
          frozenFrames > submittedFrames ||
          time(frozenFrames * frame) < native.snapshot.position) {
        throw const AudioException('protocol', 'Invalid PCM recovery cursor');
      }
      final cursor = frozenFrames * frame;
      // 源游标恰好落在段界时，只有撤销紧邻的前段才需要丢弃它的滤波历史。
      // 正常播完的前段仍属于连续波形，升采样甚至可能已播出后段的首帧。
      final resetPhase =
          item._boundary == cursor ||
          _alsoRemoving.keys.any((entry) => entry._boundary == cursor);
      // 冻结游标可能已跨过段界，不能用上次广播的位置结束撤销段。
      final played = cursor.clamp(item._start, item._boundary ?? written);
      frozenPosition = time(item._prefix + played - item._start);
      for (final other in retained) {
        if (other._done.isCompleted) continue;
        if (_alsoRemoving[other] case final outcome?) {
          final consumed = cursor.clamp(
            other._start,
            other._boundary ?? written,
          );
          other._finish(
            outcome,
            frozenPosition: time(other._prefix + consumed - other._start),
          );
          continue;
        }
        _restore(other, cursor, resetPhase: resetPhase);
      }
    } catch (error) {
      if (native._terminal) {
        finish(await native.done);
        return;
      }
      // 游标失败只阻止恢复。共享冻结期间另行撤销的段仍保留自己的终态。
      final failure = AudioResult(
        AudioOutcome.failed,
        error: _asAudioError(error),
      );
      for (final other in retained) {
        other._finish(_alsoRemoving[other] ?? failure);
      }
      rethrow;
    } finally {
      item._finish(result, frozenPosition: frozenPosition);
      await native.stop();
    }
  }

  void _restore(SequenceStream other, int cursor, {required bool resetPhase}) {
    final end = other._boundary ?? written;
    final start = cursor.clamp(other._start, end);
    if (other._decoder == null &&
        end > start &&
        written - start > history.length) {
      throw const AudioException(
        'protocol',
        'PCM recovery cursor outside window',
      );
    }
    if (start == end && other._boundary != null) {
      complete(other);
    } else {
      if (other._decoder != null) {
        other._replay = end - start;
      } else {
        final offset = start % history.length;
        final first = (end - start).clamp(0, history.length - offset);
        other._staged.add(
          Uint8List.sublistView(history, offset, offset + first),
        );
        other._staged.add(
          Uint8List.sublistView(history, 0, end - start - first),
        );
        if (other._unsent case final tail?) {
          other._staged.add(tail);
          other._unsent = null;
        }
      }
      // 新输出打开前没有设备快照。先按旧代偏移保存已播放的位置，
      // 让重开失败或此时停止的保留段也能报告冻结进度，不发送虚假的设备事件。
      if (start > other._start) {
        other._snapshot = project(
          other,
          AudioSnapshot(
            state: AudioState.buffering,
            inputClosed: false,
            position: time(start),
          ),
        );
      }
      other._resumePcm = (
        native._generation,
        cursor ~/ frame,
        start == cursor && !resetPhase,
      );
      other._prefix += start - other._start;
      // 正在等待预存批次排完的生产者必须跟随保留段，不能丢弃它等待的回执。
      if (other._ready.isCompleted) other._ready = Completer<void>();
      other._pcm = null;
      other._native = null;
      handedOff = true;
    }
  }
}
