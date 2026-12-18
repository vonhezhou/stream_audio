import Foundation
import AVFoundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

/// Serial control/conversion queue; the audio render callback never touches input storage.
final class PcmOutput: NativeOutput {
  private let queue = DispatchQueue(label: "dev.streamaudio.pcm")
  private let generation: Int64
  private let event: ([String: Any]) -> Void
  private let rate: Int
  private let channels: Int
  private let frame: Int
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
  private var node: AVAudioPlayerNode?
  private var format: AVAudioFormat?
  private var timer: DispatchSourceTimer?
  private var paused: Bool
  private var ended = false
  private var closed = false
  private var running = false
  private var started = false
  private var scheduled = 0
  private enum Drain { case idle, pending, confirmed }
  private var drain = Drain.idle
  private var rendered: Int64 = 0
  private var totalBytes: Int64 = 0
  private var lastState = ""
  private var lastEvent = Date.distantPast
  private var observers: [NSObjectProtocol] = []
  #if os(macOS)
  private var routeObserver: DefaultOutputObserver?
  private func observeDefaultOutput() throws {
    let observer = DefaultOutputObserver(queue: queue)
    try observer.start { [weak self] error in
      guard let self = self, !self.closed else { return }
      if let error = error {
        self.emit("failed", code: "nativeFailure", message: "Unable to read default audio output: \(error)")
      } else {
        self.emit("failed", code: "routeChanged", message: "Default audio output changed; open a new stream")
      }
      self.shutdown()
    }
    routeObserver = observer
  }
  #endif
  private let progress = OutputGuard()
  private func observe(_ name: Notification.Name, object: AnyObject? = nil, code: String) {
    observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] notification in
      #if os(iOS)
      if name == AVAudioSession.interruptionNotification,
        (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue != AVAudioSession.InterruptionType.began.rawValue { return }
      #endif
      // Audio engine notifications arrive on an internal queue. Never tear down
      // synchronously in the notification handler.
      self?.queue.async { [weak self] in
        guard let self = self, !self.closed else { return }
        self.emit("failed", code: code, message: "Audio output changed; open a new stream")
        self.shutdown()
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
  func open(_ result: @escaping FlutterResult) { queue.async {
    do {
      let engine = AVAudioEngine(), node = AVAudioPlayerNode()
      guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(self.rate), channels: AVAudioChannelCount(self.channels)) else {
        self.reply(result, FlutterError(code: "unsupportedFormat", message: "Invalid output format", details: nil)); return
      }
      self.engine = engine; self.node = node; self.format = format
      engine.attach(node); engine.connect(node, to: engine.mainMixerNode, format: format)
      #if os(macOS)
      try self.observeDefaultOutput()
      #endif
      try engine.start()
      self.observe(.AVAudioEngineConfigurationChange, object: engine, code: "routeChanged")
      #if os(iOS)
      self.observe(AVAudioSession.interruptionNotification, code: "audioInterrupted")
      self.observe(AVAudioSession.routeChangeNotification, code: "routeChanged")
      self.observe(AVAudioSession.mediaServicesWereLostNotification, code: "mediaServicesReset")
      self.observe(AVAudioSession.mediaServicesWereResetNotification, code: "mediaServicesReset")
      #endif
      self.reply(result)
      let timer = DispatchSource.makeTimerSource(queue: self.queue)
      timer.schedule(deadline: .now(), repeating: .milliseconds(10))
      timer.setEventHandler { [weak self] in self?.pump() }
      self.timer = timer; timer.resume()
    } catch {
      self.reply(result, FlutterError(code: "nativeFailure", message: "\(error)", details: nil)); self.shutdown()
    }
  } }
  func call(_ method: String, bytes: Data?, result incoming: @escaping FlutterResult) {
    if method == "write" {
      guard let bytes = bytes, bytes.count <= maxWrite else {
        incoming(FlutterError(code: bytes == nil ? "invalidInput" : "inputTooLarge", message: "Invalid PCM write", details: nil)); return
      }
      guard !writeInFlight else { incoming(FlutterError(code: "busy", message: "Write pending", details: nil)); return }
      writeInFlight = true
    }
    let result: FlutterResult = { value in
      if method == "write" { self.writeInFlight = false }
      incoming(value)
    }
    queue.async {
    func error(_ code: String, _ message: String) { self.reply(result, FlutterError(code: code, message: message, details: nil)) }
    if self.closed { error("inputClosed", "Stream ended"); return }
    switch method {
    case "write":
      guard !self.ended else { error("inputClosed", "EOF accepted"); return }
      guard let bytes = bytes else { error("invalidInput", "Expected PCM bytes"); return }
      guard bytes.count <= self.maxWrite else { error("inputTooLarge", "Write exceeds limit"); return }
      guard self.pending == nil else { error("busy", "Write pending"); return }
      self.pending = (bytes, result); self.admit()
    case "pause": self.paused = true; self.node?.pause(); self.running = false; self.reply(result)
    case "resume": self.paused = false; self.reply(result)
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
  private func admit() {
    guard let (bytes, result) = pending else { return }
    let free = boundedDecodedInput ? max(0, min(capacity - size, (decoded - scheduled) * frame - size)) : capacity - size
    let count = min(bytes.count - pendingOffset, free)
    for index in pendingOffset..<(pendingOffset + count) { ring[(head + size) % capacity] = bytes[index]; size += 1 }
    pendingOffset += count; totalBytes += Int64(count)
    if pendingOffset == bytes.count { pending = nil; pendingOffset = 0; reply(result) }
  }
  private func pump() {
    guard !closed, let node = node, let format = format else { return }
    admit()
    if running && !ended && scheduled == 0 && size < frame { node.pause(); running = false }
    while size >= frame && scheduled < decoded {
      // Coalesce tiny writes before allocating system buffers. A small input
      // capacity still makes progress; EOF always schedules the final short tail.
      let batch = min(max(1, rate / 100), decoded, capacity / frame)
      if size / frame < batch && !ended { break }
      let frames = min(size / frame, decoded - scheduled, max(1, rate / 20))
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
      size -= frames * frame; scheduled += frames
      // 逐块请求播放完成会在节点停止前累积系统调度对象。渲染后即可归还内容容量。
      node.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
        guard let self = self else { return }
        self.queue.async {
          guard !self.closed else { return }
          self.scheduled -= frames; self.rendered += Int64(frames); self.pump()
        }
      }
      admit()
    }
    if ended && size == 0 && totalBytes > 0 && drain == .idle {
      // EOF 可能晚于最后一块的调度甚至渲染。用一个静音帧确认整条输出已播放，
      // 不计入内容位置和水位。等待回调期间不能因内容队列已空而暂停节点。
      guard let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1),
        let samples = tail.floatChannelData else {
        emit("failed", code: "nativeFailure", message: "Drain buffer allocation failed"); shutdown(); return
      }
      tail.frameLength = 1
      for channel in 0..<channels { samples[channel][0] = 0 }
      drain = .pending
      node.scheduleBuffer(tail, completionCallbackType: .dataPlayedBack) { [weak self] _ in
        guard let self = self else { return }
        self.queue.async {
          guard !self.closed else { return }
          self.drain = .confirmed
          self.pump()
        }
      }
    }
    let available = scheduled + size / frame
    if !paused && !running && (available > 0 || drain == .pending) && (ended || available >= (started ? resume : startup)) {
      node.play(); running = true; started = true
    }
    if ended && size == 0 && scheduled == 0 && (totalBytes == 0 || drain == .confirmed) { emit("completed"); shutdown(); return }
    let now = Int64(ProcessInfo.processInfo.systemUptime * 1000)
    if progress.stalled(now: now, position: rendered, eof: ended, paused: paused) {
      emit("failed", code: "outputStalled", message: "No playback progress for 10 seconds after EOF"); shutdown(); return
    }
    emit(paused ? "paused" : ended ? "draining" : running ? "playing" : "buffering")
  }
  private func emit(_ state: String, code: String? = nil, message: String? = nil) {
    let now = Date()
    if state == lastState && now.timeIntervalSince(lastEvent) < 0.1 { return }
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
    observers.forEach { NotificationCenter.default.removeObserver($0) }; observers.removeAll()
    #if os(macOS)
    routeObserver?.stop(); routeObserver = nil
    #endif
    if let (_, result) = pending { reply(result, FlutterError(code: "cancelled", message: "Stream stopped", details: nil)) }
    pending = nil; node?.stop(); engine?.stop(); node = nil; engine = nil
    ring.removeAll(); size = 0; scheduled = 0
  }
}
