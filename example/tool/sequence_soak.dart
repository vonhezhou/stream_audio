import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:stream_audio/stream_audio.dart';
import 'package:stream_audio_platform_interface/stream_audio_platform_interface.dart';

import '../integration_test/support/sequence_probe.dart';

const batches = int.fromEnvironment('SOAK_BATCHES', defaultValue: 9600);
const timing = bool.fromEnvironment('SEQUENCE_TIMING');
const shortBlocks = bool.fromEnvironment('SHORT_BLOCK_TIMING');
const shortOgg = String.fromEnvironment('SHORT_OGG');
const short = shortOgg != '';
const deadline = Duration(seconds: 5);

const opening = bool.fromEnvironment('SEQUENCE_OPEN_TIMING');
Map<String, int>? _opening;
const delivery = bool.fromEnvironment('SEQUENCE_DELIVERY_TIMING');
final _received = Queue<(int, int)>();
const traceHandoff = bool.fromEnvironment('SEQUENCE_HANDOFF');
VoidCallback? _afterReply;

// 仅在独立压测入口包裹输出通道。输出快照直接转发，开流诊断另查控制消息和 ready 的身份。
class _TimingBinding extends WidgetsFlutterBinding {
  @override
  BinaryMessenger createBinaryMessenger() =>
      _TimingMessenger(super.createBinaryMessenger());
}

class _TimingMessenger extends BinaryMessenger {
  _TimingMessenger(this.delegate);
  final BinaryMessenger delegate;
  // 同一解码器最多一个待确认块，跨请求时后继首块可以先就绪。
  final _replies = <int, (int, int, int)>{};
  int _segment = 0;

  Future<ByteData?>? _handoff(String channel, ByteData data) {
    final call = const StandardMethodCodec().decodeMethodCall(data);
    if (call.method == 'writeDecoded') {
      final args = call.arguments as Map;
      final source = args['source'] as int;
      final offset = args['offset'] as int;
      final length = args['length'] as int;
      if (offset == 0) _segment++;
      final segment = _segment;
      return delegate.send(channel, data)?.then((value) {
        final received = DateTime.now().microsecondsSinceEpoch;
        if (_replies.containsKey(source)) {
          throw StateError('Unconfirmed PCM write');
        }
        _replies[source] = (offset, length, received);
        // 固定在第五段 ADTS 的半段处，不把错过的注入挪到别的块。
        if (segment == 5 && offset + length == 18432) _afterReply?.call();
        return value;
      });
    }
    if (call.method == 'acceptDecoded') {
      final source = (call.arguments as Map)['playerId'] as int;
      final (offset, length, received) = _replies.remove(source)!;
      final sent = DateTime.now().microsecondsSinceEpoch;
      final response = delegate.send(channel, data);
      stdout.writeln(
        jsonEncode({
          'phase': 'blockReply',
          'source': source,
          'offset': offset,
          'length': length,
          'receivedUs': received,
          'acceptUs': sent,
        }),
      );
      return response;
    }
    return delegate.send(channel, data);
  }

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    if (traceHandoff &&
        channel == 'dev.streamaudio/control' &&
        message != null) {
      return _handoff(channel, message);
    }
    final trace = _opening;
    if (trace == null ||
        message == null ||
        (channel != 'dev.streamaudio/control' &&
            !channel.startsWith('dev.streamaudio/decoder/'))) {
      return delegate.send(channel, message);
    }
    final call = const StandardMethodCodec().decodeMethodCall(message);
    final args = call.arguments;
    if (call.method == 'listen' &&
        channel.startsWith('dev.streamaudio/decoder/')) {
      trace['slot'] = int.parse(channel.split('/').last);
      trace['listenSendUs'] = DateTime.now().microsecondsSinceEpoch;
      return delegate.send(channel, message);
    }
    final create =
        call.method == 'create' &&
        args is Map &&
        args['reuseDecoderEvents'] == true;
    final open =
        call.method == 'open' &&
        args is Map &&
        args['config']['decodeOnly'] == true;
    if (!create && !open) return delegate.send(channel, message);
    if (open) trace['id'] = args['playerId'] as int;
    final name = call.method;
    trace['${name}SendUs'] = DateTime.now().microsecondsSinceEpoch;
    return delegate.send(channel, message)?.then((value) {
      trace['${name}ReplyUs'] = DateTime.now().microsecondsSinceEpoch;
      return value;
    });
  }

  @override
  Future<void> handlePlatformMessage(
    String channel,
    ByteData? data,
    ui.PlatformMessageResponseCallback? callback,
  ) async {
    ui.channelBuffers.push(channel, data, (reply) => callback?.call(reply));
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) {
    if (opening &&
        handler != null &&
        channel.startsWith('dev.streamaudio/decoder/')) {
      var first = true;
      delegate.setMessageHandler(channel, (data) {
        if (first) {
          final now = DateTime.now().microsecondsSinceEpoch;
          first = false;
          final ready =
              const StandardMethodCodec().decodeEnvelope(data!) as Map;
          if (ready['type'] != 'ready') {
            throw StateError('Expected decoder ready');
          }
          _opening!['readyId'] = ready['playerId'] as int;
          _opening!['readyReceiveUs'] = now;
        }
        return handler(data);
      });
      return;
    }
    if (!delivery ||
        handler == null ||
        !channel.startsWith('dev.streamaudio/events/')) {
      delegate.setMessageHandler(channel, handler);
      return;
    }
    // 每个输出通道的首条消息是 ready，之后的快照按原序交付。
    var ready = false;
    delegate.setMessageHandler(channel, (data) {
      final start = DateTime.now().microsecondsSinceEpoch;
      final result = handler(data);
      if (ready && data != null) {
        _received.add((start, DateTime.now().microsecondsSinceEpoch));
      }
      ready = true;
      return result;
    });
  }
}

Future<void> main() async {
  if (delivery || opening) _TimingBinding();
  WidgetsFlutterBinding.ensureInitialized();
  final clock = Stopwatch()..start();
  const channel = MethodChannel('dev.streamaudio/example-reliability');
  File? playback;
  Timer? sampler;
  Future<void> sampling = Future.value();
  void record(String phase, Map<String, Object> fields) {
    final line = jsonEncode({
      'phase': phase,
      'pid': pid,
      'elapsedUs': clock.elapsedMicroseconds,
      'rssBytes': ProcessInfo.currentRss,
      ...fields,
    });
    if (playback case final file?) {
      file.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
    } else {
      stdout.writeln(line);
    }
  }

  try {
    if (!kReleaseMode ||
        !(Platform.isMacOS || Platform.isAndroid) ||
        batches < 3 ||
        batches % 3 != 0) {
      throw StateError(
        'Expected macOS or Android Release and complete codec cycles',
      );
    }
    if (Platform.isAndroid) {
      final dir = await channel.invokeMethod<String>('preparePerformance');
      if (dir == null) throw StateError('Missing soak log directory');
      playback = File('$dir/playback.jsonl')..writeAsStringSync('');
      final resources = File('$dir/resources.jsonl')..writeAsStringSync('');
      runApp(const ColoredBox(color: Color(0xff101010)));
      Future<void> sample() async {
        final stats = (await channel.invokeMapMethod<String, Object?>(
          'resources',
        ))!;
        final line = jsonEncode({
          'pid': pid,
          'elapsedMs': clock.elapsedMilliseconds,
          'rssBytes': ProcessInfo.currentRss,
          'cpuMs': (stats['processCpuUs'] as int) ~/ 1000,
          'pssBytes': stats['pssBytes'] as int,
        });
        resources.writeAsStringSync(
          '$line\n',
          mode: FileMode.append,
          flush: true,
        );
      }

      await sample();
      sampler = Timer.periodic(const Duration(seconds: 30), (_) {
        sampling = sampling.then((_) => sample());
      });
    }
    final mode = Platform.environment['SEQUENCE_MODE'] ?? 'decoded';
    final ms = int.parse(Platform.environment['SEQUENCE_SHORT_MS'] ?? '384');
    if (short
        ? (!Platform.isMacOS ||
              !const {'pcm', 'oggOpus'}.contains(mode) ||
              !const {12, 24, 48, 96}.contains(ms))
        : ms != 384) {
      throw ArgumentError('Invalid short sequence configuration');
    }
    const durationMs = int.fromEnvironment('SHORT_DURATION_MS');
    if (durationMs != 0 &&
        (!short || durationMs < ms * 3 || durationMs % ms != 0)) {
      throw ArgumentError('Expected complete short segments');
    }
    final count = durationMs == 0 ? batches : durationMs ~/ ms;
    final segmentUs = ms * 1000;
    final mixedDelivery = delivery && !short;
    if (mixedDelivery && mode != 'decoded') {
      throw ArgumentError('Mixed snapshot timing requires decoded mode');
    }
    final traceInput = shortBlocks || mixedDelivery;
    final fixedSupply =
        const bool.fromEnvironment('SEQUENCE_NODE_CLOCK') &&
        Platform.environment['SEQUENCE_FIXED_SUPPLY'] == '1';
    final longSupply =
        fixedSupply && Platform.environment['SEQUENCE_LONG_SUPPLY'] == '1';
    final edgeSupply =
        fixedSupply && Platform.environment['SEQUENCE_EDGE_SUPPLY'] == '1';
    if (edgeSupply && longSupply) {
      throw ArgumentError('Choose one supply timing profile');
    }
    if (fixedSupply &&
        (ms != 12 || count != 630 || (shortBlocks && !edgeSupply))) {
      throw ArgumentError(
        'Expected 630 short 12 ms segments; block tracing requires edge supply',
      );
    }
    // 仅在独立 macOS 压测进程中模拟 Dart 线程无法调度，原生设备继续播放。
    final stallMs = int.parse(Platform.environment['SEQUENCE_STALL_MS'] ?? '0');
    final busyStall =
        const bool.fromEnvironment('SEQUENCE_MAIN_CPU') &&
        Platform.environment['SEQUENCE_BUSY_STALL'] == '1';
    final trigger = Platform.environment['SEQUENCE_TRIGGER'];
    final afterReply =
        Platform.environment['SEQUENCE_STALL_AFTER_REPLY'] == '1';
    if (afterReply &&
        (!traceHandoff ||
            trigger != null ||
            count != 12 ||
            mode != 'decoded' ||
            stallMs != 650)) {
      throw ArgumentError('Expected --handoff, 12 mixed segments and 650 ms');
    }
    final handoff = const {'lead', 'adts', 'paired'}.contains(trigger);
    if (trigger != null) {
      if (!timing ||
          !Platform.isMacOS ||
          mode != 'decoded' ||
          count < 33 ||
          (handoff
              ? stallMs != 320 || short
              : !const {'boundary', 'full'}.contains(trigger)) ||
          !const {320, 430, 650}.contains(stallMs)) {
        throw ArgumentError(
          'Expected macOS timing build, 33+ segments and a supported trigger and delay',
        );
      }
    } else if (stallMs != 0 &&
        (!Platform.isMacOS ||
            mode != 'decoded' ||
            !const {200, 650}.contains(stallMs))) {
      throw ArgumentError.value(stallMs, 'SEQUENCE_STALL_MS');
    }
    final expectedStalls = handoff
        ? (trigger == 'paired' ? 10 : 5)
        : trigger != null
        ? 6
        : (stallMs == 0 ? 0 : (count + 156) ~/ 160);
    var stalls = 0;
    const codecs = ['mp3', 'adts', 'oggOpus'];
    final codec = codecs.indexOf(mode);
    if (codec < 0 && !const {'single', 'pcm', 'decoded'}.contains(mode)) {
      throw ArgumentError.value(mode, 'SEQUENCE_MODE');
    }
    final decoded = mode == 'decoded' || codec >= 0;
    final single = mode == 'single';
    final pcm = PcmInput(sampleRate: 48000, channels: 1);
    // 裸 PCM 的输入环也计入 buffered。24 ms 输入 + 476 ms 调度共 500 ms。
    final chunk = Uint8List(min(ms, 24) * 96);
    final limits = decoded
        ? AudioBufferLimits()
        : AudioBufferLimits(
            inputCapacityBytes: chunk.length,
            maxWriteBytes: chunk.length,
            decodedCapacity: Duration(milliseconds: 500 - min(ms, 24)),
          );
    final files = <(ByteAudioInput, Uint8List)>[
      (
        const Mp3Input(),
        base64Decode(const String.fromEnvironment('SILENT_MP3')),
      ),
      (
        const AdtsInput(),
        base64Decode(const String.fromEnvironment('SILENT_ADTS')),
      ),
      (
        const OggOpusInput(),
        base64Decode(
          short
              ? jsonDecode(shortOgg)['SILENT_OGG_$ms'] as String
              : const String.fromEnvironment('SILENT_OGG'),
        ),
      ),
    ];
    final probe = SequenceProbe(
      StreamAudioPlatform.instance,
      keepHistory: false,
    );
    StreamAudioPlatform.instance = probe;
    final preparation = Platform.environment['SEQUENCE_PREPARATION'];
    double? outputRate;
    if (preparation != null) {
      if (!const bool.fromEnvironment('SEQUENCE_FINE_TIMING') ||
          !const {'direct', 'wait', 'format', 'query'}.contains(preparation)) {
        throw ArgumentError.value(preparation, 'SEQUENCE_PREPARATION');
      }
      if (preparation == 'format' || preparation == 'query') {
        const output = MethodChannel('dev.streamaudio/output-probe');
        outputRate = await output.invokeMethod<double>('outputFormat');
        if (outputRate == null || outputRate <= 0) {
          throw StateError('Missing output format');
        }
      }
      if (preparation == 'wait' || preparation == 'format') {
        await Future<void>.delayed(const Duration(seconds: 10));
      }
    }
    record('start', {
      'preparation': ?preparation,
      'outputRate': ?outputRate,
      'platform': Platform.operatingSystem,
      if (traceHandoff) ...{'handoffTiming': true, 'dartHandoff': true},
      if (afterReply) 'stallAfterReply': true,
      'stallMs': stallMs,
      if (const bool.fromEnvironment('SEQUENCE_MAIN_CPU')) ...{
        'busyStall': busyStall,
        'taskPaging': true,
      },
      'trigger': ?trigger,
      'mode': mode,
      'requests': single ? 1 : count,
      'batches': count,
      'segmentUs': segmentUs,
      if (delivery) 'deliveryTiming': true,
      if (opening && decoded) 'openingTiming': true,
      if (opening && decoded) 'workerTiming': true,
      if (const bool.fromEnvironment('SEQUENCE_NODE_CLOCK')) ...{
        'nodeClock': true,
        if (const bool.fromEnvironment('SEQUENCE_FINE_TIMING'))
          'fineTiming': true,
        'tapMode': Platform.environment['SEQUENCE_TAP'] ?? 'full',
      },
      if (fixedSupply) 'fixedSupply': true,
      if (longSupply) 'longSupply': true,
      if (edgeSupply) 'edgeSupply': true,
      if (fixedSupply) 'supplyWriteTiming': true,
      if (const bool.fromEnvironment('SEQUENCE_NODE_CLOCK') &&
          Platform.environment['SEQUENCE_DEFER_PAUSE'] == '3')
        'boundedHold': true,
      if (const bool.fromEnvironment('SEQUENCE_NODE_CLOCK') &&
          Platform.environment['SEQUENCE_DEFER_PAUSE'] == '1')
        'deferEmptyPause': true,
      if (const bool.fromEnvironment('SEQUENCE_NODE_CLOCK') &&
          Platform.environment['SEQUENCE_DEFER_PAUSE'] == '2')
        'holdUntilReady': true,
      if (const bool.fromEnvironment('SEQUENCE_RENDER_TIMING'))
        'renderTiming': true,
      if (decoded && shortBlocks) 'shortBlocks': true,
      if (decoded && traceInput) 'inputTiming': true,
      'os': Platform.operatingSystemVersion,
      'dart': Platform.version,
      'bytes': files.map((f) => f.$2.length).toList(),
    });
    final sequence = await AudioSequence.create(buffers: limits)
        .timeout(deadline);
    final device = probe.output;
    final pending = <SequenceStream>[];
    var completed = 0,
        gaps = 0,
        position = 0,
        maxBuffered = 0,
        backwards = false;
    var waiting = false;
    var state = 'initial', buffered = 0, lastEventUs = 0;
    final wall = Stopwatch()..start();
    // 分开记录等旧解码器释放、创建并打开新解码器的时间。
    var requestedAt = 0, allocatingAt = 0, maxWaitUs = 0, maxOpenUs = 0;
    var allocationUs = 0;
    if ((short || mixedDelivery) && decoded) {
      device.onDecoderRequest = () {
        if (opening) _opening = {};
        if (traceInput) allocationUs = DateTime.now().microsecondsSinceEpoch;
        allocatingAt = wall.elapsedMicroseconds;
        maxWaitUs = max(maxWaitUs, allocatingAt - requestedAt);
      };
    }
    var previousEpochUs = 0, previousPositionUs = 0, previousBufferedUs = 0;
    var tick = 0, lastDelay = 0, delayedAt = 0;
    final heartbeat = timing
        ? Timer.periodic(const Duration(milliseconds: 20), (_) {
            final current = wall.elapsedMicroseconds;
            final delay = current - tick - 20000;
            if (delay >= 10000) {
              lastDelay = delay;
              delayedAt = DateTime.now().microsecondsSinceEpoch;
            }
            tick = current;
          })
        : null;
    void progress(String phase) => record(phase, {
      if (timing) ...{
        'epochUs': DateTime.now().microsecondsSinceEpoch,
        'lastBlockUs': device.lastBlockUs,
        'lastAckUs': device.lastAckUs,
        'pendingBlocks': device.pendingBlocks,
        'tickAgeUs': wall.elapsedMicroseconds - tick,
        'lastDelayUs': lastDelay,
        'delayedAtUs': delayedAt,
      },
      if (short || mixedDelivery) ...{
        'maxWaitUs': maxWaitUs,
        'maxOpenUs': maxOpenUs,
        'waitingForDecoder': decoded && requestedAt > allocatingAt,
        if (timing && phase == 'gap') ...{
          'previousEpochUs': previousEpochUs,
          'previousPositionUs': previousPositionUs,
          'previousBufferedUs': previousBufferedUs,
        },
      },
      'completed': completed,
      'opens': device.openCount,
      'decoders': device.decoderCount,
      'marks': device.markCount,
      'positionUs': position,
      'state': state,
      'bufferedUs': buffered,
      'lastEventAgeUs': wall.elapsedMicroseconds - lastEventUs,
      'maxBufferedUs': maxBuffered,
      'gaps': gaps,
      'stalls': stalls,
      'backwards': backwards,
      'wallUs': wall.elapsedMicroseconds,
    });
    // 每隔六段选一次 Ogg → MP3 → ADTS，固定五轮，不能把错过的目标移到下一轮。
    var leadIndex = 0, adtsIndex = 0;
    void stall() {
      stalls++;
      progress('stall');
      if (busyStall) {
        // 与等时长 sleep 对照，验证主线程 CPU 时钟能否区分计算与阻塞。
        final spin = Stopwatch()..start();
        while (spin.elapsedMilliseconds < stallMs) {}
      } else {
        sleep(Duration(milliseconds: stallMs));
      }
      if (timing) progress('wake');
    }

    if (afterReply) _afterReply = stall;
    if (handoff) {
      device.onFirstBlock = (index) {
        if (adtsIndex >= 5 || index != 5 + 6 * adtsIndex) return;
        adtsIndex++;
        progress('adtsFirst');
        if (trigger != 'lead') stall();
      };
    }
    final sub = device.events.listen((event) {
      final listenUs = delivery ? DateTime.now().microsecondsSinceEpoch : 0;
      final now = event.position.inMicroseconds;
      final reset = now < position;
      if (reset) backwards = true;
      position = now;
      lastEventUs = wall.elapsedMicroseconds;
      state = event.state.name;
      buffered = event.buffered.inMicroseconds;
      maxBuffered = max(maxBuffered, buffered);
      // 末段内容耗尽到设备 EOF 回执之间不再需要下一段。
      final empty =
          event.state == AudioState.buffering &&
          now > 0 &&
          now < count * segmentUs;
      if (reset) progress('clockReset');
      if (empty && !waiting) {
        gaps++;
        progress('gap');
      }
      waiting = empty;
      if ((short || mixedDelivery) && timing) {
        previousEpochUs = DateTime.now().microsecondsSinceEpoch;
        previousPositionUs = now;
        previousBufferedUs = buffered;
      }
      if (delivery) {
        final (received, returned) = _received.removeFirst();
        stdout.writeln(
          jsonEncode({
            'phase': 'delivery',
            'positionUs': now,
            'state': state,
            'receivedUs': received,
            'returnedUs': returned,
            'listenUs': listenUs,
          }),
        );
      }
      if (afterReply) return;
      if (handoff) {
        final begin = (2 + 6 * leadIndex) * segmentUs;
        if (leadIndex < 5 &&
            now > begin &&
            now < begin + segmentUs &&
            buffered >= 450000 &&
            event.state == AudioState.playing) {
          leadIndex++;
          progress('oggLead');
          if (trigger != 'adts') stall();
        }
        return;
      }
      // 每五段一次，六次覆盖每种编码两轮。错过目标不挪到其他段补做。
      final anchor = (3 + 5 * stalls) * segmentUs;
      final ready = switch (trigger) {
        'boundary' => now == anchor,
        'full' =>
          now > anchor && now < anchor + segmentUs && buffered >= 450000,
        _ => completed >= 3 + 160 * stalls && buffered >= 450000,
      };
      if (stalls < expectedStalls &&
          event.state == AudioState.playing &&
          ready) {
        stall();
      }
    });
    final timer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => progress('playing'),
    );
    Future<void> collect() async {
      final stream = pending.removeAt(0);
      final result = await stream.done.timeout(deadline);
      final snapshot = stream.snapshot;
      if (result.outcome != AudioOutcome.completed ||
          snapshot?.position.inMicroseconds !=
              (single ? segmentUs * count : segmentUs) ||
          snapshot?.buffered != Duration.zero) {
        throw StateError(
          'Request $completed ${stream.input.runtimeType} ended at ${snapshot?.position}: ${result.error}',
        );
      }
      completed++;
    }

    var invalid = false;
    try {
      for (var n = 0; n < (single ? 1 : count); n++) {
        if (pending.length == 2) await collect();
        final (input, bytes) = files[codec >= 0 ? codec : n % files.length];
        if (short || mixedDelivery) {
          requestedAt = wall.elapsedMicroseconds;
          allocatingAt = decoded ? -1 : requestedAt;
        }
        final requestUs = traceInput
            ? DateTime.now().microsecondsSinceEpoch
            : 0;
        final stream = await sequence
            .openStream(decoded ? input : pcm)
            .timeout(deadline);
        if (short || mixedDelivery) {
          if (allocatingAt < 0) throw StateError('Missing decoder request');
          maxOpenUs = max(maxOpenUs, wall.elapsedMicroseconds - allocatingAt);
        }
        pending.add(stream);
        int? delay, begin, end;
        final interval = edgeSupply ? 3 : 30;
        if (fixedSupply &&
            n > 0 &&
            n % interval == 0 &&
            (!edgeSupply || n <= 624)) {
          // 仅推迟后继首写。短延迟覆盖回调前后，保留末尾一组正常请求供排空。
          final index = (n ~/ interval - 1) % 4;
          delay = edgeSupply
              ? 7 + index
              : longSupply
              ? const [15, 30, 75, 90][index]
              : 15 + index * 5;
          begin = DateTime.now().microsecondsSinceEpoch;
          await Future<void>.delayed(Duration(milliseconds: delay));
          end = DateTime.now().microsecondsSinceEpoch;
        }
        final opened = _opening;
        _opening = null;
        final submitUs = traceInput || delay != null
            ? DateTime.now().microsecondsSinceEpoch
            : 0;
        if (decoded) {
          await stream.write(bytes).timeout(deadline);
        } else {
          for (var i = 0; i < (ms ~/ min(ms, 24)) * (single ? count : 1); i++) {
            await stream.write(chunk).timeout(deadline);
          }
        }
        await stream.endInput().timeout(deadline);
        // 测量首写前不编码或输出日志，避免把诊断开销算到后继供给路径。
        if (delay != null) {
          stdout.writeln(
            jsonEncode({
              'phase': 'supply',
              'segment': n + 1,
              'delayMs': delay,
              'beginUs': begin,
              'endUs': end,
              'submitUs': submitUs,
            }),
          );
        }
        if (decoded && traceInput) {
          // 只记录请求阶段时钟，避免每段采样 RSS。封口后再写诊断行。
          stdout.writeln(
            jsonEncode({
              'phase': 'input',
              'segment': n + 1,
              'requestUs': requestUs,
              'allocationUs': allocationUs,
              'submitUs': submitUs,
              if (opening) 'opening': opened,
            }),
          );
        }
      }
      while (pending.isNotEmpty) {
        await collect();
      }
      progress('drained');
      invalid =
          completed != (single ? 1 : count) ||
          device.decoderCount != (decoded ? count : 0) ||
          device.openCount != 1 ||
          device.markCount != (single ? 1 : count) ||
          position != count * segmentUs ||
          maxBuffered > 500000 ||
          backwards ||
          stalls != expectedStalls ||
          (handoff && (leadIndex != 5 || adtsIndex != 5)) ||
          gaps != 0 ||
          sequence.currentStream != null;
    } catch (error, stack) {
      progress('interrupted');
      // 清理也可能超时，先保存导致中断的错误。
      record('playbackError', {
        'error': error.toString(),
        'stack': stack.toString(),
      });
      await stdout.flush();
      rethrow;
    } finally {
      heartbeat?.cancel();
      timer.cancel();
      await sub.cancel();
      await sequence.dispose().timeout(deadline);
    }
    record('disposed', {});
    if (!short) await Future<void>.delayed(const Duration(seconds: 35));
    sampler?.cancel();
    await sampling;
    if (Platform.isAndroid) {
      await channel.invokeMethod<void>('finishPerformance');
    }
    record('finished', {});
    if (invalid) throw StateError('Unexpected playback counters');
    await stdout.flush();
    exit(0);
  } catch (error, stack) {
    record('failed', {'error': error.toString(), 'stack': stack.toString()});
    await stdout.flush();
    exit(1);
  }
}
