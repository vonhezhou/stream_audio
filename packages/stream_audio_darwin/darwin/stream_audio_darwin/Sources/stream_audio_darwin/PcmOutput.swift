import Foundation
import AVFoundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

#if SEQUENCE_TIMING || SEQUENCE_BLOCK_TIMING || SEQUENCE_DELIVERY_TIMING
func writeSequenceTiming(_ line: String) {
  let bytes = Data(line.utf8)
  let file = FileHandle.standardError
  #if SEQUENCE_DELIVERY_TIMING
  let start = Int64(Date().timeIntervalSince1970 * 1000000)
  #endif
  file.write(bytes)
  #if SEQUENCE_DELIVERY_TIMING
  // 只测写调用经过的墙钟时间。长间隔也可能来自线程被抢占。
  let end = Int64(Date().timeIntervalSince1970 * 1000000)
  if end - start >= 1000 {
    file.write(Data("PCM_SLOW \(start) \(end) \(line)".utf8))
  }
  #endif
}
#endif

#if SEQUENCE_NODE_CLOCK
// 仅用于独立静音夹具。混音器静音，在它上游识别每帧的唯一浮点位型。
private final class NodeClockCapture {
  static let base: UInt32 = 0x20000000
  private let lock = NSLock()
  private var rows = [String]()
  // 同一份诊断构建保留帧标记、静音和尾段，只改变 tap 的实际工作。
  let mode = ProcessInfo.processInfo.environment["SEQUENCE_TAP"] ?? "full"
  private var buffers = 0
  private var ranges = 0
  private var overflow = false

  func append(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
    lock.lock(); defer { lock.unlock() }
    buffers += 1
    if mode == "count" { return }
    guard !overflow, rows.count < 32768, let samples = buffer.floatChannelData,
          time.isSampleTimeValid else { overflow = true; return }
    #if FREEZE_PROBE
    guard time.sampleRate == buffer.format.sampleRate else { overflow = true; return }
    if buffer.format.channelCount == 2 {
      for f in 0..<Int(buffer.frameLength) where samples[1][f] != -samples[0][f] {
        overflow = true; return
      }
    }
    #else
    guard time.sampleRate == 48000 else { overflow = true; return }
    #endif
    let count = Int(buffer.frameLength)
    let host: Int64 = time.isHostTimeValid ? Int64(AVAudioTime.seconds(forHostTime: time.hostTime) * 1000000) : -1
    var line = "PCM_NODE \(time.sampleTime) \(host) \(count)"
    var i = 0
    while i < count {
      if samples[0][i] == 0 { i += 1; continue }
      let start = i
      let bits = samples[0][i].bitPattern
      i += 1
      while i < count && samples[0][i].bitPattern == bits &+ UInt32(i-start) { i += 1 }
      ranges += 1
      guard ranges <= 65536 else { overflow = true; return }
      line += " \(start):\(Int64(bits)-Int64(Self.base)):\(i-start)"
    }
    rows.append(line)
  }

  func report() {
    lock.lock()
    let copy = rows, invalid = overflow, count = buffers
    lock.unlock()
    writeSequenceTiming("PCM_TAP \(mode) \(count)\n")
    if mode != "full" { return }
    if invalid { writeSequenceTiming("PCM_NODE_INVALID\n"); return }
    writeSequenceTiming(copy.joined(separator: "\n") + "\n")
  }
}
#endif

/// Serial control/conversion queue; the audio render callback never touches input storage.
final class PcmOutput: NativeOutput {
  private let queue = DispatchQueue(label: "dev.streamaudio.pcm")
  private let generation: Int64
  private let event: ([String: Any]) -> Void
  private let rate: Int
  private let channels: Int
  private let frame: Int
  private var decodedWrite = false
  private let boundedDecodedInput: Bool
  private let maxWrite: Int
  private let capacity: Int
  private let decoded: Int
  private let startup: Int
  private let resume: Int
  private var ring: [UInt8]
  private var writeInFlight = false // Accessed only on Flutter main thread.
  private var head = 0
  private var size = 0
  private var pendingOffset = 0
  private var pending: (Data, FlutterResult)?
  private var engine: AVAudioEngine?
  #if SEQUENCE_NODE_CLOCK
  private let nodeClock = NodeClockCapture()
  private let pauseMode = ProcessInfo.processInfo.environment["SEQUENCE_DEFER_PAUSE"] ?? "0"
  private var deferEmptyPause: Bool { pauseMode == "1" || pauseMode == "2" || pauseMode == "3" }
  private var warmStarts = 0
  #if FREEZE_PROBE
  private var pairFrames = [Int]()
  #endif
  private var expired = 0
  #endif
  private var node: AVAudioPlayerNode?
  private var format: AVAudioFormat?
  private var timer: DispatchSourceTimer?
  private var paused: Bool
  // 独立于设备 EOF。每个标记都是当前代内的绝对内容帧。
  #if os(macOS)
  // 段末复核设备可能与其他引擎启动竞争。允许短 PCM 提前调度，字节和帧水位不变。
  static let maxPendingPcmBoundaries = 6
  #else
  static let maxPendingPcmBoundaries = 3
  #endif
  private var boundaries: [Int64] = []
  #if MP3_EXPORT_PROBE
  private(set) var peakBoundaries = 0
  private(set) var peakBufferedFrames = 0
  #endif
  #if SEQUENCE_TIMING
  // 压测专用。队列记录写入完成，主线程记录回执；短片段诊断单独缩短主线程采样和报告门槛。
  #if SHORT_SEQUENCE_TIMING || SEQUENCE_FINE_TIMING
  private static let mainPeriod = 10
  private static let delayThreshold: Int64 = 20000
  #else
  private static let mainPeriod = 20
  private static let delayThreshold: Int64 = 100000
  #endif
  private var mainTimer: DispatchSourceTimer?
  private var previousPump: Int64 = 0
  private var previousMain: Int64 = 0
  #if SEQUENCE_MAIN_CPU
  // 主队列固定在主线程。PCM 串行队列可能换线程，不能对其线程时钟跨回调求差。
  private struct MainSample {
    let wall = PcmOutput.epochUs
    let uptime = DispatchTime.now().uptimeNanoseconds
    let thread = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    let process = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
    // 与主线程计时共用采样端点，计数覆盖整个进程。读取失败时让离线校验拒绝该区间。
    let pages: (Int32, Int32, Int32) = {
      var info = proc_taskinfo()
      let size = Int32(MemoryLayout<proc_taskinfo>.size)
      guard proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size) == size else {
        return (-1, -1, -1)
      }
      return (info.pti_faults, info.pti_pageins, info.pti_cow_faults)
    }()
  }
  private var lastSample: MainSample?

  private func measureMain() {
    precondition(Thread.isMainThread)
    let now = MainSample()
    defer { lastSample = now }
    guard let old = lastSample, now.wall - old.wall >= Self.delayThreshold else { return }
    writeSequenceTiming("PCM_DELAY main \(old.wall) \(now.wall)\n")
    let elapsed = (now.uptime - old.uptime) / 1000
    let busy = (now.thread - old.thread) / 1000
    let process = (now.process - old.process) / 1000
    writeSequenceTiming("PCM_CPU \(old.wall) \(now.wall) \(elapsed) \(busy) \(process) "
      + "\(old.pages.0) \(old.pages.1) \(old.pages.2) "
      + "\(now.pages.0) \(now.pages.1) \(now.pages.2)\n")
  }
  #endif

  private static func beat(_ source: String, _ previous: inout Int64) {
    let now = epochUs
    if previous != 0 && now - previous >= delayThreshold {
      let line = "PCM_DELAY \(source) \(previous) \(now)\n"
      writeSequenceTiming(line)
    }
    previous = now
  }
  #if SEQUENCE_RAW_TIMING
  private let delayEveryFrames = Int64(ProcessInfo.processInfo.environment["SEQUENCE_QUEUE_STRIDE"] ?? "") ?? 0
  private let delayWriteAt = Int64(ProcessInfo.processInfo.environment["SEQUENCE_DELAY_WRITE_AT"] ?? "") ?? -1
  #endif
  private var admittedUs: Int64 = 0
  private var repliedUs: Int64 = 0
  private static var epochUs: Int64 { Int64(Date().timeIntervalSince1970 * 1000000) }
  #endif
  private var ended = false
  private var closed = false
  private var running = false
  // 逻辑缓冲已经耗尽，节点仅在等待已标记边界的后继时短暂保持运行。
  private var idleUntil: DispatchTime?
  private var started = false
  private var scheduled = 0
  private var scheduledBuffers: Int { queuedBuffers.count }
  private static let tailFlushMs = 5
  private var tailFlushPending = false
  #if TAIL_PROBE
  private var peakScheduledBuffers = 0
  private var tailFlushRequests = 0
  #endif
  private enum Drain { case idle, pending, confirmed }
  private var drain = Drain.idle
  private var rendered: Int64 = 0
  // 每次重置节点后，第一次 play 前的调度范围保证不含断供静音。
  private var continuousEnd: Int64 = 0
  private var pausedCursor: Int64 = 0
  private var playerOrigin: Int64 = 0
  private var clockOrigin: Int64 = 0
  // 以补写后的两个累计渲染位置验证内容起点。
  private var refillCheck: (before: Int64, block: Int64, firstOrigin: Int64?)?
  private var shortRefillEnd: Int64 = 0
  private var scheduleRevision = 0
  // 保存已调度缓冲的引用，回调归还容量时同步释放。键为内容首帧。
  private var queuedBuffers = [Int64: AVAudioPCMBuffer]()
  private var totalBytes: Int64 = 0
  private var lastState = ""
  private var lastEvent = Date.distantPast
  private var observers: [NSObjectProtocol] = []
  #if os(macOS)
  private var routeObserver: DefaultOutputObserver?
  private func observeDefaultOutput(_ properties: OutputDeviceProperties = SystemOutputDeviceProperties()) throws {
    let observer = DefaultOutputObserver(queue: queue, properties: properties)
    try observer.start { [weak self] error in
      guard let self = self, !self.closed else { return }
      self.invalidateRoute(error)
    }
    routeObserver = observer
  }

  private func checkControlRoute(freezing: Bool) -> FlutterError? {
    do {
      guard try routeObserver?.matchesForControl(freezing: freezing) == true else {
        return invalidateRoute(nil)
      }
    } catch {
      return invalidateRoute(error)
    }
    if let error = recordedInvalidation { return finishInvalidation(error) }
    return nil
  }

  @discardableResult
  private func invalidateRoute(_ error: Error?) -> FlutterError {
    let code = error == nil ? "routeChanged" : "nativeFailure"
    let message = error.map { "Unable to read default audio output: \($0)" }
      ?? "Default audio output changed; open a new stream"
    return finishInvalidation(recordInvalidation(code, message))
  }
  #endif

  // 通知可能来自引擎内部线程。只同步保存首个原因，设备操作仍留在控制队列。
  private let invalidationLock = NSLock()
  private var invalidation: FlutterError?

  private func recordInvalidation(_ code: String, _ message: String) -> FlutterError {
    invalidationLock.lock()
    defer { invalidationLock.unlock() }
    if let error = invalidation { return error }
    let error = FlutterError(code: code, message: message, details: nil)
    invalidation = error
    return error
  }

  @discardableResult
  private func finishInvalidation(_ error: FlutterError) -> FlutterError {
    if !closed {
      emit("failed", code: error.code, message: error.message)
      shutdown()
    }
    return error
  }

  private var recordedInvalidation: FlutterError? {
    invalidationLock.lock()
    defer { invalidationLock.unlock() }
    return invalidation
  }

  // 渲染或排空的回调可能在失效处理前入队。此时保留最后确认的位置，
  // 由已排队的失效处理统一报告失败并释放输出。
  private func acceptsPlaybackCallback(_ revision: Int) -> Bool {
    !closed && scheduleRevision == revision && recordedInvalidation == nil
  }

  private func replyFrozen(_ result: @escaping FlutterResult, _ cursor: Int64) {
    DispatchQueue.main.async { [self] in
      guard let error = recordedInvalidation else { result(cursor); return }
      // 即使游标先入主队列，仍须让失败事件先于命令错误抵达 Dart。
      queue.async { [self] in
        finishInvalidation(error)
        reply(result, error)
      }
    }
  }

  private let progress = OutputGuard()
  private func observe(_ name: Notification.Name, object: AnyObject? = nil, code: String) {
    observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] notification in
      #if os(iOS)
      if name == AVAudioSession.interruptionNotification,
        (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue != AVAudioSession.InterruptionType.began.rawValue { return }
      #endif
      guard let self else { return }
      let error = self.recordInvalidation(code, "Audio output changed; open a new stream")
      self.queue.async { [weak self] in
        self?.finishInvalidation(error)
      }
    })
  }

  static func validate(_ config: [String: Any]) -> String? {
    if let policy = config["audioSessionPolicy"] as? String, policy != "external" { return "unsupportedFormat" }
    guard let i = config["input"] as? [String: Any] else { return "invalidInput" }
    guard i["kind"] as? String == "pcm" else { return "unsupportedFormat" }
    guard let b = config["buffers"] as? [String: Any] else { return "invalidInput" }
    func n(_ m: [String: Any], _ k: String) -> Int64 { (m[k] as? NSNumber)?.int64Value ?? -1 }
    let rate = n(i, "sampleRate"), channels = n(i, "channels"), max = n(b, "maxWriteBytes")
    let cap = n(b, "inputCapacityBytes"), decoded = n(b, "decodedCapacityUs")
    guard (8000...192000).contains(rate), (1...2).contains(channels),
      i["sampleFormat"] as? String == "s16le", i["layout"] as? String == "interleaved",
      (1...1048576).contains(max), cap >= max, cap <= 16777216, cap >= channels * 2,
      (1...5000000).contains(decoded), decoded * rate >= 1000000,
      (0...decoded).contains(n(b, "startupWatermarkUs")),
      (0...decoded).contains(n(b, "resumeWatermarkUs")) else { return "invalidInput" }
    return nil
  }
  init(generation: Int64, config: [String: Any], event: @escaping ([String: Any]) -> Void) {
    self.generation = generation; self.event = event
    let i = config["input"] as! [String: Any], b = config["buffers"] as! [String: Any]
    rate = (i["sampleRate"] as! NSNumber).intValue
    channels = (i["channels"] as! NSNumber).intValue; frame = channels * 2
    boundedDecodedInput = config["boundedDecodedInput"] as? Bool ?? false
    maxWrite = (b["maxWriteBytes"] as! NSNumber).intValue
    capacity = (b["inputCapacityBytes"] as! NSNumber).intValue
    decoded = (b["decodedCapacityUs"] as! NSNumber).intValue * rate / 1000000
    startup = (b["startupWatermarkUs"] as! NSNumber).intValue * rate / 1000000
    resume = (b["resumeWatermarkUs"] as! NSNumber).intValue * rate / 1000000
    ring = [UInt8](repeating: 0, count: capacity)
    paused = config["startPaused"] as? Bool ?? false
  }
  private func reply(_ result: @escaping FlutterResult, _ error: FlutterError? = nil) {
    DispatchQueue.main.async { result(error) }
  }
  func open(_ result: @escaping FlutterResult) { queue.async { [self] in
    do {
      let engine = AVAudioEngine(), node = AVAudioPlayerNode()
      guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(self.rate), channels: AVAudioChannelCount(self.channels)) else {
        self.reply(result, FlutterError(code: "unsupportedFormat", message: "Invalid output format", details: nil)); return
      }
      // 连接主混音器时已可能收到配置变化，先绑定设备、引擎及会话通知。
      #if os(macOS)
      do { try self.observeDefaultOutput() }
      catch is DefaultOutputObserver.ChangedDuringStart {
        self.reply(result, FlutterError(code: "routeChanged", message: "Default output changed while opening", details: nil))
        self.shutdown()
        return
      }
      #endif
      self.observe(.AVAudioEngineConfigurationChange, object: engine, code: "routeChanged")
      #if os(iOS)
      self.observe(AVAudioSession.interruptionNotification, code: "audioInterrupted")
      self.observe(AVAudioSession.routeChangeNotification, code: "routeChanged")
      self.observe(AVAudioSession.mediaServicesWereLostNotification, code: "mediaServicesReset")
      self.observe(AVAudioSession.mediaServicesWereResetNotification, code: "mediaServicesReset")
      #endif
      self.engine = engine; self.node = node; self.format = format
      engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: format)
      #if ENGINE_OPEN_PROBE
      try self.injectOpeningEvent(engine, connected: true)
      #endif
      #if SEQUENCE_NODE_CLOCK
      #if FREEZE_PROBE
      precondition(self.channels * self.rate == 48000 && self.channels <= 2)
      #else
      precondition(self.channels == 1 && self.rate == 48000)
      #endif
      engine.mainMixerNode.outputVolume = 0
      if self.nodeClock.mode != "off" {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { [nodeClock = self.nodeClock] buffer, time in
          nodeClock.append(buffer, time)
        }
      }
      #endif
      try engine.start()
      #if ENGINE_OPEN_PROBE
      try self.injectOpeningEvent(engine, connected: false)
      #endif
      self.reply(result)
      let timer = DispatchSource.makeTimerSource(queue: self.queue)
      timer.schedule(deadline: .now(), repeating: .milliseconds(10))
      #if SEQUENCE_TIMING
      #if SEQUENCE_FINE_TIMING
      writeSequenceTiming("PCM_PROBE \(Self.mainPeriod) \(Self.delayThreshold)\n")
      #endif
      let mainTimer = DispatchSource.makeTimerSource(queue: .main)
      mainTimer.schedule(deadline: .now(), repeating: .milliseconds(Self.mainPeriod))
      mainTimer.setEventHandler { [weak self] in
        guard let self = self else { return }
        #if SEQUENCE_MAIN_CPU
        self.measureMain()
        #else
        Self.beat("main", &self.previousMain)
        #endif
      }
      self.mainTimer = mainTimer; mainTimer.resume()
      timer.setEventHandler { [weak self] in
        guard let self = self else { return }
        Self.beat("pcm", &self.previousPump)
        self.pump(flushTail: true)
      }
      #else
      timer.setEventHandler { [weak self] in self?.pump(flushTail: true) }
      #endif
      self.timer = timer; timer.resume()
    } catch {
      self.reply(result, FlutterError(code: "nativeFailure", message: "\(error)", details: nil)); self.shutdown()
    }
  } }
  func call(_ method: String, bytes: Data?, result incoming: @escaping FlutterResult) {
    let writing = method == "write" || method == "writeDecoded"
    let limit = method == "writeDecoded" ? 65536 : maxWrite
    if writing {
      guard let bytes = bytes, bytes.count <= limit else {
        incoming(FlutterError(code: bytes == nil ? "invalidInput" : "inputTooLarge", message: "Invalid PCM write", details: nil)); return
      }
      guard !writeInFlight else { incoming(FlutterError(code: "busy", message: "Write pending", details: nil)); return }
      writeInFlight = true
    }
    #if SEQUENCE_TIMING && SEQUENCE_RAW_TIMING
    let receivedUs = Self.epochUs
    #endif
    let result: FlutterResult = { value in
      if writing { self.writeInFlight = false }
      #if SEQUENCE_TIMING
      if writing { self.repliedUs = Self.epochUs }
      #endif
      incoming(value)
    }
    queue.async {
    func error(_ code: String, _ message: String) { self.reply(result, FlutterError(code: code, message: message, details: nil)) }
    // 通知先记录原因再排队清理。已排队的命令不能抢先确认写入或完成空流。
    if let failure = self.recordedInvalidation {
      self.reply(result, self.finishInvalidation(failure))
      return
    }
    if self.closed { error("inputClosed", "Stream ended"); return }
    switch method {
    case "write", "writeDecoded":
      self.decodedWrite = method == "writeDecoded"
      guard !self.ended else { error("inputClosed", "EOF accepted"); return }
      guard let bytes = bytes else { error("invalidInput", "Expected PCM bytes"); return }
      guard bytes.count <= limit else { error("inputTooLarge", "Write exceeds limit"); return }
      guard self.pending == nil else { error("busy", "Write pending"); return }
      #if SEQUENCE_TIMING && SEQUENCE_RAW_TIMING
      // 专用裸 PCM 夹具。按累计字节定位分块，记录平台调用至主线程回执的时序。
      let queuedUs = Self.epochUs
      let end = self.totalBytes + Int64(bytes.count)
      let length = bytes.count
      self.pending = (bytes, { value in
        func finish() {
          let ackUs = Self.epochUs
          result(value)
          writeSequenceTiming("PCM_RAW \(end) \(length) \(receivedUs) \(queuedUs) \(ackUs)\n")
        }
        // 仅推迟选中写入的成功回执，保持主队列可运行，保留单次在途限制。
        if value == nil && method == "write" && end - Int64(length) == self.delayWriteAt {
          writeSequenceTiming("PCM_RAW_DELAY \(end) \(Self.epochUs)\n")
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(66)) { finish() }
        } else {
          finish()
        }
      })
      #else
      self.pending = (bytes, result)
      #endif
      self.admit()
    case "pause": self.pauseOutput(align: true); self.reply(result)
    case "resume":
      let resuming = self.paused
      if resuming {
        #if os(macOS)
        // 旧节点可能仍有排队内容，重排缓冲和播放前先核对当前设备。
        if let failure = self.checkControlRoute(freezing: false) {
          self.reply(result, failure)
          return
        }
        #endif
        self.prepareResume()
      }
      self.paused = false; self.reply(result)
      self.pump(resuming: resuming)
      return
    case "freezePcm":
      self.pauseOutput(align: false)
      #if os(macOS)
      // 先暂停再查询，避免等待 CoreAudio 时继续播放被撤销的内容。
      if let failure = self.checkControlRoute(freezing: true) {
        self.reply(result, failure)
        return
      }
      #endif
      let cursor = max(self.rendered, self.pausedCursor)
      self.replyFrozen(result, cursor)
      return
    case "markPcm":
      guard !self.ended, self.pending == nil, self.totalBytes % Int64(self.frame) == 0,
            self.boundaries.count < Self.maxPendingPcmBoundaries else { error("invalidInput", "Invalid PCM boundary"); return }
      self.boundaries.append(self.totalBytes / Int64(self.frame))
      #if MP3_EXPORT_PROBE
      self.peakBoundaries = max(self.peakBoundaries, self.boundaries.count)
      #endif
      self.reply(result)
    case "endInput":
      guard self.pending == nil else { error("busy", "Write pending"); return }
      self.ended = true
      guard self.totalBytes % Int64(self.frame) == 0 else {
        error("truncatedInput", "Incomplete PCM frame")
        self.emit("failed", code: "truncatedInput", message: "Incomplete PCM frame"); self.shutdown(); return
      }
      self.reply(result)
    default: error("invalidInput", "PCM accepts byte writes only"); return
    }
    self.pump()
  } }
  // AVAudioPlayerNode 直接续播会回到当前块内更早的位置。只在可以定位到
  // 已排入的内容时重排，无法分配首块或游标不可信时保留原节点的续播路径。
  private func prepareResume() {
    guard let node = node, pausedCursor > rendered, pausedCursor < rendered + Int64(scheduled) else { return }
    let starts = queuedBuffers.keys.sorted()
    var next = rendered
    var suffix: AVAudioPCMBuffer?
    for start in starts {
      guard start == next, let buffer = queuedBuffers[start] else { return }
      next += Int64(buffer.frameLength)
      if start < pausedCursor && pausedCursor < next {
        let skip = Int(pausedCursor - start)
        let count = AVAudioFrameCount(next - pausedCursor)
        guard let part = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: count),
              let src = buffer.floatChannelData, let dst = part.floatChannelData else { return }
        part.frameLength = count
        for channel in 0..<channels {
          dst[channel].update(from: src[channel] + skip, count: Int(count))
        }
        suffix = part
      }
    }
    guard next == rendered + Int64(scheduled) else { return }

    // stop 会触发旧内容及 EOF 的完成回调。旧代不能重复归还容量或提早确认排空。
    scheduleRevision += 1
    node.stop()
    drain = .idle
    let old = queuedBuffers
    queuedBuffers = [:]
    scheduled = Int(next - pausedCursor)
    clockOrigin = 0
    playerOrigin = pausedCursor
    rendered = pausedCursor
    continuousEnd = next
    if let suffix = suffix { schedule(node, suffix, pausedCursor) }
    for start in starts where start >= pausedCursor {
      if let buffer = old[start] { schedule(node, buffer, start) }
    }
  }

  private func schedule(_ node: AVAudioPlayerNode, _ buffer: AVAudioPCMBuffer, _ submitted: Int64) {
    let revision = scheduleRevision
    let frames = Int(buffer.frameLength)
    #if FREEZE_PROBE
    if CommandLine.arguments[1] == "warmPair12" && submitted >= 2784 { pairFrames.append(frames) }
    #endif
    queuedBuffers[submitted] = buffer
    #if TAIL_PROBE
    peakScheduledBuffers = max(peakScheduledBuffers, scheduledBuffers)
    #endif
    // 逐块请求播放完成会在节点停止前累积系统调度对象。渲染后即可归还内容容量。
    #if SEQUENCE_RENDER_TIMING
    let scheduledUs = Self.epochUs
    #endif
    node.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
      #if SEQUENCE_RENDER_TIMING
      let callbackUs = Self.epochUs
      #endif
      guard let self = self else { return }
      self.queue.async {
        guard self.acceptsPlaybackCallback(revision) else { return }
        #if SEQUENCE_RENDER_TIMING
        let dequeuedUs = Self.epochUs
        #if SEQUENCE_TIMING && SEQUENCE_RAW_TIMING && SEQUENCE_NODE_CLOCK
        // 只在静音诊断构建延迟串行队列处理，不阻塞渲染回调或主线程。
        let end = submitted + Int64(frames)
        let delay = self.delayEveryFrames > 0 && end % self.delayEveryFrames == 0
        if delay { Thread.sleep(forTimeInterval: 0.0087) }
        let readyUs = delay ? Self.epochUs : 0
        #endif
        #endif
        self.queuedBuffers[submitted] = nil
        self.scheduled -= frames
        self.rendered += Int64(frames)
        if self.refillCheck != nil { self.verifyRefillClock(submitted, frames) }
        self.pump(flushTail: true)
        #if SEQUENCE_RENDER_TIMING
        // 回调入口只取时钟。提交的帧区间独立于回调顺序，便于检查漏报和错序。
        let finishedUs = Self.epochUs
        #if SEQUENCE_TIMING && SEQUENCE_RAW_TIMING && SEQUENCE_NODE_CLOCK
        if delay { writeSequenceTiming("PCM_SLOT_DELAY \(end) \(dequeuedUs) \(readyUs)\n") }
        #endif
        writeSequenceTiming("PCM_RENDER \(submitted) \(frames) \(scheduledUs) \(callbackUs) \(dequeuedUs) \(finishedUs)\n")
        #endif
      }
    }
    #if SEQUENCE_RENDER_TIMING && SHORT_SEQUENCE_TIMING
    // 回调入口可能已经迟于实际渲染。另记调度返回，区分调用跨过回调与整次调用都在回调前。
    writeSequenceTiming("PCM_SUBMIT \(submitted) \(Self.epochUs)\n")
    #endif
  }

  private func verifyRefillClock(_ submitted: Int64, _ frames: Int) {
    guard let check = refillCheck else { return }
    refillCheck = nil
    guard submitted + Int64(frames) == rendered else { return }
    // 短段有更多回执。仅在对齐的累计位置取样，跨请求的零头不参与校准。
    let distance = rendered - playerOrigin
    let limit = 2 * check.block
    let step = shortRefillEnd > playerOrigin ? max(1, check.block / 4) : check.block
    if distance < limit { refillCheck = check }
    guard distance > 0, distance <= limit, distance.isMultiple(of: step) else { return }
    guard let time = playerClock(), time >= clockOrigin else {
      refillCheck?.firstOrigin = nil
      return
    }
    #if FREEZE_PROBE
    // 前两个回执模拟同样迟到一周期，后续仍读取真实播放器时钟。
    let paired = CommandLine.arguments[1] == "warmLateChainPairResume" && distance <= 1024
    let origin = paired ? clockOrigin : time - distance
    writeSequenceTiming("REFILL_CHECK \(distance) \(time) \(clockOrigin) \(origin)\n")
    #else
    let origin = time - distance
    #endif
    guard origin >= check.before, origin - clockOrigin <= check.block else {
      refillCheck?.firstOrigin = nil
      return
    }
    if origin == check.firstOrigin {
      clockOrigin = origin
      // 极短请求可能在首次检查交叠前已耗尽。新起点经回执确认后，仅覆盖当下已排入的范围。
      if running && shortRefillEnd > playerOrigin && rendered >= continuousEnd {
        continuousEnd = rendered + Int64(scheduled)
      }
    }
    // 首对回执可能同样迟到。短段在原有范围内继续取样，让后续一致的回执修正起点。
    refillCheck?.firstOrigin = origin
  }

  private func playerClock() -> Int64? {
    guard let node = node, let last = node.lastRenderTime, last.isSampleTimeValid,
          let time = node.playerTime(forNodeTime: last), time.isSampleTimeValid,
          time.sampleRate == Double(rate), time.sampleTime >= 0 else { return nil }
    return time.sampleTime
  }

  private func playerFrame() -> Int64? {
    guard let time = playerClock(), time >= clockOrigin,
          time - clockOrigin <= Int64.max - playerOrigin else { return nil }
    return playerOrigin + (time - clockOrigin)
  }

  private func pauseOutput(align: Bool) {
    paused = true; idleUntil = nil
    // 短段内暂停不重排节点，恢复后保留同一时间轴上尚未完成的校准。
    if rendered >= shortRefillEnd { refillCheck = nil }
    guard running, rendered < continuousEnd, let node = node else {
      node?.pause(); running = false; return
    }
    #if FREEZE_PROBE
    let late = CommandLine.arguments[1] == "pauseLate"
    let start = DispatchTime.now().uptimeNanoseconds
    if CommandLine.arguments[1] == "pauseRace", let before = playerClock() { probePauseRace(before) }
    #endif
    // 普通暂停尽量紧跟一次渲染，减少读取播放器时间后又播出一块的机会。
    // 只在本输出的串行控制队列短暂等待。撤销请求必须立即冻结。
    if align, rendered >= shortRefillEnd, let first = node.lastRenderTime, first.isSampleTimeValid {
      let deadline = DispatchTime.now() + .milliseconds(12)
      while DispatchTime.now() < deadline {
        guard let now = node.lastRenderTime, now.isSampleTimeValid,
              now.sampleTime == first.sampleTime else { break }
        Thread.sleep(forTimeInterval: 0.001)
      }
    }
    // 短请求按小块归还，冻结时不把补写期间的静音计作已播内容。
    let sample = rendered < shortRefillEnd ? nil : playerFrame()
    #if FREEZE_PROBE
    if late, let before = playerClock() { probePauseRace(before) }
    #endif
    node.pause()
    running = false
    if let frame = sample { pausedCursor = max(pausedCursor, min(frame, continuousEnd)) }
    #if FREEZE_PROBE
    let us = (DispatchTime.now().uptimeNanoseconds - start) / 1000
    writeSequenceTiming("PAUSE_CLOCK \(align ? 1 : 0) \(us) \(pausedCursor) \(rendered) \(scheduleRevision)\n")
    #endif
  }

  private func admit() {
    guard let (bytes, result) = pending else { return }
    let free = boundedDecodedInput || decodedWrite ? max(0, min(capacity - size, (decoded - scheduled) * frame - size)) : capacity - size
    let count = min(bytes.count - pendingOffset, free)
    #if FREEZE_PROBE
    let copyStart = DispatchTime.now().uptimeNanoseconds
    #endif
    if count > 0 {
      // 按当前准入量拷贝，跨环尾最多分两次，避免逐字节取模阻塞后继调度。
      let tail = (head + size) % capacity
      let first = min(count, capacity - tail)
      bytes.withUnsafeBytes { source in
        ring.withUnsafeMutableBytes { target in
          let start = source.baseAddress!.advanced(by: pendingOffset)
          target.baseAddress!.advanced(by: tail).copyMemory(from: start, byteCount: first)
          if first < count {
            target.baseAddress!.copyMemory(from: start.advanced(by: first), byteCount: count - first)
          }
        }
      }
      size += count
    }
    #if FREEZE_PROBE
    if count > 0 { writeSequenceTiming("PCM_COPY \(count) \((DispatchTime.now().uptimeNanoseconds - copyStart) / 1000)\n") }
    #endif
    pendingOffset += count; totalBytes += Int64(count)
    #if MP3_EXPORT_PROBE
    peakBufferedFrames = max(peakBufferedFrames, scheduled + size / frame)
    #endif
    if pendingOffset == bytes.count {
      #if SEQUENCE_TIMING
      admittedUs = Self.epochUs
      #if SEQUENCE_HANDOFF
      if decodedWrite {
        // 在输出队列固定本次接纳位置。主线程回执可能落后于其他控制任务。
        let end = totalBytes, length = bytes.count, admitted = admittedUs
        pending = nil; pendingOffset = 0
        reply({ value in
          let replying = Self.epochUs
          result(value)
          writeSequenceTiming("PCM_ACK \(end) \(length) \(admitted) \(replying)\n")
        })
        return
      }
      #endif
      #if SHORT_SEQUENCE_TIMING && SEQUENCE_BLOCK_TIMING
      // 仅诊断独立短文件。按累计 PCM 字节与解码窗口读取一一配对。
      if decodedWrite {
        let line = "PCM_ADMIT \(totalBytes) \(bytes.count) \(admittedUs)\n"
        writeSequenceTiming(line)
      }
      #endif
      #endif
      pending = nil; pendingOffset = 0; reply(result)
    }
  }
  // 前段已封口时可以低于水位起播。短尾调度与节点启动必须使用相同条件。
  private var shouldStart: Bool {
    let available = scheduled + size / frame
    return !paused && !running && (available > 0 || drain == .pending) &&
      (ended || !boundaries.isEmpty || available >= (started ? resume : startup))
  }

  // 首个不足批量的完整帧启动半个合并周期的等待。后续输入不延长等待，
  // 不逐写入排任务。回调只重新检查本输出，暂停、封口和关闭仍由 pump 判断。
  private func requestTailFlush() {
    guard !tailFlushPending else { return }
    tailFlushPending = true
    #if TAIL_PROBE
    tailFlushRequests += 1
    #endif
    queue.asyncAfter(deadline: .now() + .milliseconds(Self.tailFlushMs)) { [weak self] in
      guard let self = self else { return }
      self.tailFlushPending = false
      self.pump(flushTail: true)
    }
  }

  private func pump(flushTail: Bool = false, resuming: Bool = false) {
    guard !closed, let node = node, let format = format else { return }
    if let failure = recordedInvalidation {
      finishInvalidation(failure)
      return
    }
    admit()
    if running && !ended && scheduled == 0 && size < frame {
      shortRefillEnd = 0
      refillCheck = nil
      #if os(macOS)
      // 裸 PCM 可能在写入回执或段末标记抵达前耗尽。继续使用同一等待期限，
      // 解码器持有独立恢复窗口，仍只在已标记的段末等候。
      if boundaries.first == rendered || (!decodedWrite && !boundedDecodedInput) {
        idleUntil = .now() + .milliseconds(50)
      }
      #endif
      #if SEQUENCE_NODE_CLOCK
      // 3 保留旧的仅段末等待对照，4 使用生产策略。
      if pauseMode == "3" {
        if boundaries.first != rendered { idleUntil = nil }
      } else if pauseMode != "4" { idleUntil = deferEmptyPause ? .distantFuture : nil }
      #endif
      if idleUntil == nil { node.pause() }
      running = false
    }
    // 到期后由串行泵暂停，即使首块同时抵达也走原恢复路径。
    if let deadline = idleUntil, DispatchTime.now() >= deadline {
      idleUntil = nil
      node.pause()
      #if SEQUENCE_NODE_CLOCK
      expired += 1
      #endif
    }
    #if os(macOS)
    // 进度跨过段末就能让上层确认前段，不能等整条输出排空后才复核。
    let confirmingBoundary = rendered > 0 && boundaries.first.map { rendered >= $0 } == true
    if confirmingBoundary && checkControlRoute(freezing: false) != nil { return }
    #endif
    // 越界即上报，不等待常规的 100ms 进度节流。
    while let target = boundaries.first, rendered >= target {
      boundaries.removeFirst()
      lastState = ""
    }
    // 在输入环等封口或恢复水位。写入受阻时先暂停再调度，避免等写入和等封口互锁。
    var hold = false
    if !running && size >= frame && !shouldStart {
      let waiting = idleUntil != nil
      hold = waiting && pending == nil
      #if SEQUENCE_NODE_CLOCK
      if pauseMode == "1" { hold = false }
      #endif
      if waiting && !hold { idleUntil = nil; node.pause() }
    }
    #if os(macOS)
    // 等待后继的节点仍在运行，必须在调度首块前复核，不能等到调用 play。
    let startingWhileIdle = idleUntil != nil && shouldStart
    if startingWhileIdle && checkControlRoute(freezing: false) != nil { return }
    #endif
    let maxBlock = max(1, rate / 20)
    var refillBlock = 0
    while !hold && size >= frame && scheduled < decoded {
      // Coalesce tiny writes before allocating system buffers. A small input
      // capacity still makes progress; EOF always schedules the final short tail.
      let batch = min(max(1, rate / 100), decoded, capacity / frame)
      let submitted = rendered + Int64(scheduled)
      let boundary = boundaries.first { $0 > submitted }
      // 只剩一个缓冲时，下次渲染回调可能已补零，写入应直接接上。
      // 渲染中的块可能已接近耗尽，但回调前仍整块计入 scheduled。
      // 扣掉至多一个最大块后不足合并批量时，不能继续等待它的回调。
      if size / frame < batch && !ended && boundary == nil && !shouldStart {
        guard running else { break }
        if scheduledBuffers > 1 {
          // 回调积压可能覆盖多个完整块。计数充足时也要让节点时钟纠正高估，
          // 但不能据此推进 rendered 或归还容量。
          let canWait = scheduled - maxBlock >= batch
          if canWait || !flushTail {
            guard let cursor = playerFrame(), cursor >= rendered, cursor <= submitted,
                  submitted - cursor <= Int64(rate * Self.tailFlushMs / 1000) else {
              if !canWait { requestTailFlush() }
              break
            }
          }
        }
      }
      // 已耗尽且暂停的节点没有未渲染内容。首次补写前重置播放器时间，
      // 从已确认的内容末端重新定位。仍在等待后继的运行节点必须保持连续。
      if !running && idleUntil == nil && scheduled == 0 && rendered > playerOrigin &&
         queuedBuffers.isEmpty && drain == .idle {
        node.stop()
        clockOrigin = 0
        playerOrigin = rendered
        continuousEnd = rendered
      }
      // 避免一个 dataRendered 回调跨越两个请求，队列仍连续提交。
      let limit = min(size / frame, decoded - scheduled, maxBlock)
      var frames = min(limit, boundary.map { Int($0 - submitted) } ?? limit)
      if refillBlock > 0 {
        frames = min(frames, refillBlock)
        refillBlock = 0
      } else if idleUntil != nil && scheduled == 0 && node.isPlaying {
        let block = 1 << (Int.bitWidth - 1 - maxBlock.leadingZeroBitCount)
        shortRefillEnd = 0
        if let end = boundary, end - submitted < Int64(2 * block) {
          shortRefillEnd = submitted + Int64(2 * block)
          refillBlock = block
        } else if size / frame >= 2 * block && decoded >= 2 * block {
          frames = block
          refillBlock = block
        }
      }
      if submitted < shortRefillEnd {
        // 不为校准把已到齐的短写入切出不足合并水位的尾部，否则下轮会等封口或回调。
        // 仅在运行中且整块仍在校准范围内时保留，首块与跨出范围的提交仍按原位置对齐。
        let step = 1 << (Int.bitWidth - (batch - 1).leadingZeroBitCount)
        let aligned = 1 + Int((shortRefillEnd - submitted - 1) % Int64(step))
        if !running || frames - aligned >= batch || submitted + Int64(frames) > shortRefillEnd {
          frames = min(frames, aligned)
        }
      }
      guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)), let samples = buffer.floatChannelData else {
        emit("failed", code: "nativeFailure", message: "PCM buffer allocation failed"); shutdown(); return
      }
      buffer.frameLength = AVAudioFrameCount(frames)
      for f in 0..<frames {
        for c in 0..<channels {
          let lo = UInt16(ring[head]); head = (head + 1) % capacity
          let hi = UInt16(ring[head]); head = (head + 1) % capacity
          samples[c][f] = Float(Int16(bitPattern: lo | hi << 8)) / 32768
        }
      }
      #if SEQUENCE_NODE_CLOCK
      precondition(submitted + Int64(frames) <= 48000 * 3600)
      for f in 0..<frames {
        precondition(samples[0][f] == 0)
        samples[0][f] = Float(bitPattern: NodeClockCapture.base + UInt32(submitted) + UInt32(f))
        #if FREEZE_PROBE
        if channels == 2 {
          precondition(samples[1][f] == 0)
          samples[1][f] = -samples[0][f]
        }
        #endif
      }
      #endif
      // 保留提交前后的读数。提交后的时钟也可能仍停留在前一个渲染周期。
      let waitingClock = idleUntil != nil && scheduled == 0 && node.isPlaying ? playerClock() : nil
      #if FREEZE_PROBE
      if let sample = waitingClock { probeRefill(sample, before: true) }
      #endif
      size -= frames * frame; scheduled += frames
      schedule(node, buffer, submitted)
      #if FREEZE_PROBE
      if let sample = waitingClock { probeRefill(sample, before: false) }
      #endif
      let afterClock = waitingClock == nil ? nil : playerClock()
      #if FREEZE_PROBE
      let observedClock = CommandLine.arguments[1].hasPrefix("warmStale") ? waitingClock : afterClock
      #else
      let observedClock = afterClock
      #endif
      if let before = waitingClock, let sample = observedClock, sample >= before,
         before >= clockOrigin && before - clockOrigin >= rendered - playerOrigin {
        clockOrigin = sample
        playerOrigin = rendered
        if refillBlock > 0 && sample - before <= Int64(maxBlock) {
          refillCheck = (before, Int64(refillBlock), nil)
        }
      }
      admit()
    }
    // 补写已调度且播放器还未走完旧范围时，两次调度间没有空洞。
    // 短段接续时写入也需检查，等渲染回执可能已经错过交叠。
    if (flushTail || rendered < shortRefillEnd) && running && rendered < continuousEnd &&
       continuousEnd - rendered <= Int64(2 * maxBlock) &&
       rendered + Int64(scheduled) > continuousEnd,
       let sample = playerFrame(), sample >= rendered && sample < continuousEnd {
      continuousEnd = rendered + Int64(scheduled)
    }
    if ended && size == 0 && totalBytes > 0 && drain == .idle {
      // EOF 可能晚于最后一块的调度甚至渲染。用一个静音帧确认整条输出已播放，
      // 不计入内容位置和水位。等待回调期间不能因内容队列已空而暂停节点。
      #if SEQUENCE_NODE_CLOCK
      // 仅在最终 EOF 排空时冲出 tap 的最后一个内容块。
      let tailFrames: AVAudioFrameCount = 9600
      #else
      let tailFrames: AVAudioFrameCount = 1
      #endif
      guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: tailFrames),
        let samples = tail.floatChannelData else {
        emit("failed", code: "nativeFailure", message: "Drain buffer allocation failed"); shutdown(); return
      }
      tail.frameLength = tailFrames
      for channel in 0..<channels {
        for f in 0..<Int(tailFrames) { samples[channel][f] = 0 }
      }
      drain = .pending
      let revision = scheduleRevision
      node.scheduleBuffer(tail, completionCallbackType: .dataPlayedBack) { [weak self] _ in
        guard let self = self else { return }
        self.queue.async {
          guard self.acceptsPlaybackCallback(revision) else { return }
          self.drain = .confirmed
          self.pump()
        }
      }
    }
    if shouldStart {
      let reuse = idleUntil != nil && node.isPlaying
      #if SEQUENCE_NODE_CLOCK
      if reuse { warmStarts += 1 }
      #endif
      idleUntil = nil
      if !reuse {
        #if os(macOS)
        // 首播和自动恢复都可能早于设备通知。显式续播和等待中的节点已经复核过。
        if !resuming && !startingWhileIdle {
          guard checkControlRoute(freezing: false) == nil else { return }
        }
        #endif
        node.play()
      }
      if rendered == playerOrigin { continuousEnd = rendered + Int64(scheduled) }
      running = true; started = true
    }
    if ended && size == 0 && scheduled == 0 && (totalBytes == 0 || drain == .confirmed) {
      #if os(macOS)
      // 属性通知可能还在控制队列中。同一轮已经确认段末时不重复读取。
      if totalBytes > 0 && !confirmingBoundary && checkControlRoute(freezing: false) != nil { return }
      #endif
      emit("completed"); shutdown(); return
    }
    let now = Int64(ProcessInfo.processInfo.systemUptime * 1000)
    #if os(macOS)
    if running {
      routeObserver?.checkWhilePlaying(nowMs: now)
      guard !closed else { return }
    }
    #endif
    // 未封口时只在起播后有写入等待容量时计时，预填和网络断供不算停滞。
    let blocked = running && pending != nil
    if progress.stalled(now: now, position: rendered, eof: ended || !boundaries.isEmpty,
                        paused: paused, blocked: blocked) {
      emit("failed", code: "outputStalled", message: "No playback progress for 10 seconds"); shutdown(); return
    }
    emit(paused ? "paused" : ended ? "draining" : running ? "playing" : "buffering")
  }
  private func emit(_ state: String, code: String? = nil, message: String? = nil) {
    let now = Date()
    if state == lastState && now.timeIntervalSince(lastEvent) < 0.1 { return }
    #if SEQUENCE_TIMING
    if state != lastState && (state == "buffering" || state == "playing") {
      let observed = Self.epochUs
      let admitted = admittedUs
      let position = rendered * 1000000 / Int64(rate)
      DispatchQueue.main.async { [self] in
        let main = Self.epochUs
        let line = "PCM_TIMING \(state) \(position) \(observed) \(main) \(admitted) \(repliedUs)\n"
        writeSequenceTiming(line)
      }
    }
    #endif
    lastState = state; lastEvent = now
    var data: [String: Any] = ["type": "snapshot", "generation": generation, "state": state,
      "positionUs": rendered * 1000000 / Int64(rate),
      "bufferedUs": state == "completed" || state == "failed" ? 0 : (scheduled + size / frame) * 1000000 / rate]
    if let code = code { data["errorCode"] = code; data["errorMessage"] = message ?? code }
    DispatchQueue.main.async { [event] in event(data) }
  }
  func close(_ done: (() -> Void)? = nil) { queue.async {
    self.shutdown()
    if let done = done { DispatchQueue.main.async(execute: done) }
  } }
  private func shutdown() {
    guard !closed else { return }
    closed = true; timer?.cancel(); timer = nil
    #if SEQUENCE_TIMING
    mainTimer?.cancel(); mainTimer = nil
    #endif
    observers.forEach { NotificationCenter.default.removeObserver($0) }; observers.removeAll()
    #if os(macOS)
    routeObserver?.stop(); routeObserver = nil
    #endif
    if let (_, result) = pending { reply(result, FlutterError(code: "cancelled", message: "Stream stopped", details: nil)) }
    pending = nil; node?.stop(); engine?.stop()
    #if SEQUENCE_NODE_CLOCK
    if nodeClock.mode != "off" { node?.removeTap(onBus: 0) }
    writeSequenceTiming("PCM_RESUME \(pauseMode) \(warmStarts)\n")
    if pauseMode == "3" || pauseMode == "4" { writeSequenceTiming("PCM_EXPIRED \(expired)\n") }
    nodeClock.report()
    #endif
    node = nil; engine = nil
    queuedBuffers.removeAll()
    ring.removeAll(); size = 0; scheduled = 0
  }
}
