
// 与 PcmOutput.swift 同文件编译。只替换引擎启动方式，不打开系统输出。
extension PcmOutput {
  func inspectTail(closed expected: Bool, base: Int64 = 0) {
    queue.sync {
      precondition(closed == expected && pending == nil && size == 0)
      if expected {
        precondition(scheduled == 0 && queuedBuffers.isEmpty && ring.isEmpty && node == nil && engine == nil)
      } else {
        precondition(rendered + Int64(scheduled) == base + 2304)
        if base > 0 && base % (1144 * 100) != 0 { return }
        print("TAIL bytes=\(OfflineProbe.chunk) peak=\(peakScheduledBuffers) queued=\(scheduledBuffers) scheduled=\(scheduled) rendered=\(rendered)")
      }
    }
  }

  // 渲染回调异步到达。在下一段尚未耗尽时检查旧缓冲，不借助 close 清理。
  func awaitTailRelease(_ base: Int64, _ done: @escaping FlutterResult) {
    queue.async {
      precondition(!self.closed && self.node != nil)
      if self.queuedBuffers.keys.contains(where: { $0 < base + 2304 }) {
        self.queue.asyncAfter(deadline: .now() + .milliseconds(1)) { self.awaitTailRelease(base, done) }
        return
      }
      precondition(self.rendered >= base + 2304 && self.rendered + Int64(self.scheduled) == base + 3328)
      self.reply(done)
    }
  }

  // 保证命令已排队，配置变化已同步记录，但清理尚排在命令之后。
  func notifyBeforeCommand(_ method: String, reply: @escaping FlutterResult) {
    let gate = DispatchSemaphore(value: 0)
    queue.async { [self] in
      observe(.AVAudioEngineConfigurationChange, object: engine!, code: "routeChanged")
      gate.wait()
      NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine!)
    }
    if method == "tick" { queue.async { self.pump(flushTail: true) } }
    call(method == "tick" ? "endInput" : method, bytes: Data(count: frame), result: reply)
    gate.signal()
  }

  private func changeRoute(_ mode: String, _ device: FakeProperties) {
    switch mode {
    case "device": device.device += 1
    case "rate": device.sampleRate = 44100
    case "channels": device.channels = [1, 1]
    case "read": device.readFailure = true
    case "engine":
      observe(.AVAudioEngineConfigurationChange, object: engine!, code: "routeChanged")
      device.duringRead = { [engine] in
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine!)
      }
    default: break
    }
  }

  func checkFirstPlay(_ mode: String, device: FakeProperties, _ done: @escaping (Bool) -> Void) {
    queue.sync {
      precondition(device.formatCallbacks.count == 2)
      // 设备读取已变化，监听回调延后至第一笔内容触发启动之后。
      changeRoute(mode, device)
    }
    call("write", bytes: Data(count: 4800)) { value in
      precondition(value == nil)
      self.call("markPcm", bytes: nil) { value in
        precondition(value == nil)
        self.queue.async { [self] in
          let valid = mode == "stable" ? started && !closed : !started && closed
          device.notify()
          self.close {
            self.inspectTail(closed: true)
            done(valid && device.removes == 1 && device.formatRemoves == 2)
          }
        }
      }
    }
  }

  func consumeEnd(_ mode: String, device: FakeProperties, boundary: Bool) {
    queue.async { [self] in
      precondition(started && rendered == 0 && device.formatCallbacks.count == 2)
      changeRoute(mode, device)
      // 在控制队列内拉过首段或 EOF 哨兵，回调随后才有机会发布进度。
      let frames = boundary ? 900 : 1200
      try! render(engine!, Array(repeating: 0, count: frames * 2), from: 0, to: frames)
      if !boundary { finishOfflineDrain() }
    }
  }

  // 离线模式没有硬件播放回执。拉过静音哨兵且收到内容渲染回调后，模拟尾帧确认。
  private func finishOfflineDrain() {
    if closed { return }
    if scheduled > 0 {
      queue.asyncAfter(deadline: .now() + .milliseconds(1)) { self.finishOfflineDrain() }
      return
    }
    precondition(rendered == 600 && drain == .pending && engine!.manualRenderingSampleTime == 1200)
    drain = .confirmed
    pump()
  }

  func openOffline(_ device: FakeProperties = FakeProperties()) throws {
    try queue.sync {
      let engine = AVAudioEngine()
      let node = AVAudioPlayerNode()
      let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                 channels: AVAudioChannelCount(channels))!
      try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
      engine.attach(node)
      engine.connect(node, to: engine.mainMixerNode, format: format)
      try engine.start()
      // 长循环不保存逐段读取记录，以免污染进程内存采样。
      device.recordFormatReads = false
      device.sampleRate = 48000
      device.channels = [2]
      try observeDefaultOutput(device)
      self.engine = engine
      self.node = node
      self.format = format
    }
  }

  func compareOffline(_ reference: [Int16], from start: Int, to end: Int) throws {
    let (engine, submitted, offered) = queue.sync {
      (self.engine!, Int(rendered) + scheduled, Int(totalBytes) / frame)
    }
    if OfflineProbe.timing == "after" && (start == 1150 || start == 2183) {
      precondition(submitted == offered)
      Thread.sleep(forTimeInterval: 0.001)
    }
    try render(engine, reference, from: start, to: end, submitted: submitted, offered: offered)
  }

  // 串行队列上完成拉取和短尾写入，让渲染回调确定排在补写以后。
  func heldTail(_ reference: [Int16], from start: Int, tail: Int, bytes: Data, inline: Bool) throws {
    try queue.sync {
      try render(engine!, reference, from: start, to: tail - 1, submitted: tail)
      precondition(pending == nil && scheduledBuffers == 2)
      let chunk = OfflineProbe.fragment ? frame : bytes.count
      for offset in stride(from: bytes.startIndex, to: bytes.endIndex, by: chunk) {
        pending = (bytes.subdata(in: offset..<(offset + chunk)), { error in precondition(error == nil) })
        admit()
        pump()
      }
      if OfflineProbe.fragment { print("tail buffers=\(scheduledBuffers) pending=\(size)") }
      precondition(size == 0, "tail pending=\(size) buffers=\(scheduledBuffers) rendered=\(rendered) submitted=\(rendered + Int64(scheduled)) clock=\(playerFrame() ?? -1)")
      let short = queuedBuffers[Int64(tail)]!
      precondition(short.frameLength == (OfflineProbe.fragment ? 1 : 120) && short.floatChannelData![0][0] == Float(tail + 1) / 32768)
      precondition(playerFrame() == Int64(tail - 1) && scheduled == 2304 && node!.isPlaying)
      if inline { try render(engine!, reference, from: tail - 1, to: 2303) }
    }
  }

  // 直接把预制的三块交给节点，排除生产输入环、回调计数和合并策略。
  func compareDirect(_ reference: [Int16]) throws {
    try queue.sync {
      let node = node!
      let engine = engine!
      func block(_ range: Range<Int>) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(range.count)
        let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: frames)!
        buffer.frameLength = frames
        for (i, frame) in range.enumerated() {
          for c in 0..<channels {
            buffer.floatChannelData![c][i] = Float(reference[frame * channels + c]) / 32768
          }
        }
        return buffer
      }
      func append(_ buffer: AVAudioPCMBuffer, at frame: Int64) {
        // 只改变宿主等待发生在提交前还是提交后，离线采样时钟不随等待推进。
        if OfflineProbe.timing == "before" { Thread.sleep(forTimeInterval: 0.001) }
        if OfflineProbe.timing == "sample" {
          let time = AVAudioTime(sampleTime: frame, atRate: engine.manualRenderingFormat.sampleRate)
          node.scheduleBuffer(buffer, at: time, options: [], completionCallbackType: .dataRendered) { _ in }
        } else {
          node.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { _ in }
          if OfflineProbe.timing == "after" { Thread.sleep(forTimeInterval: 0.001) }
          if OfflineProbe.timing == "prepare" {
            node.prepare(withFrameCount: buffer.frameLength)
          }
        }
      }
      let first = block(0..<1151)
      let body = block(1151..<2184)
      let tail = block(2184..<2304)
      let bodyAt = 1151 - OfflineProbe.lead
      let tailAt = 2184 - OfflineProbe.lead
      node.scheduleBuffer(first, completionCallbackType: .dataRendered) { _ in }
      node.play()
      try render(engine, reference, from: 0, to: bodyAt, submitted: 1151)
      append(body, at: 1151)
      try render(engine, reference, from: bodyAt, to: tailAt, submitted: 2184)
      append(tail, at: 2184)
      try render(engine, reference, from: tailAt, to: 2303)
      try render(engine, reference, from: 2303, to: 2304)
    }
  }

  // 首次错位后只拉取、不再写入。输出缺口与内容损失分开计数，仍以失败退出。
  private func diagnose(_ engine: AVAudioEngine, _ buffer: AVAudioPCMBuffer,
                        from first: Int, at frameIndex: Int, submitted: Int, offered: Int) throws -> Never {
    var seen = Set<Int>()
    var previous = first
    var silence = 0, gap = 0, duplicate = 0, backwards = 0, invalid = 0
    var next = -1
    func inspect(_ start: Int) {
      for i in start..<Int(buffer.frameLength) {
        let left = buffer.floatChannelData![0][i] * 32768
        let right = buffer.floatChannelData![1][i] * 32768
        if left == 0 && right == 0 { silence += 1; continue }
        gap += silence
        silence = 0
        guard left == -right, left > 0, left <= Float(submitted),
              left.rounded() == left else { invalid += 1; continue }
        let id = Int(left)
        if next == -1 { next = id }
        if id <= first || !seen.insert(id).inserted { duplicate += 1 }
        if id < previous { backwards += 1 }
        previous = id
      }
    }
    let clock = engine.manualRenderingSampleTime
    let pull = buffer.frameLength
    inspect(frameIndex)
    let limit = Int64(submitted + 4096)
    while engine.manualRenderingSampleTime < limit {
      let count = AVAudioFrameCount(min(256, limit - engine.manualRenderingSampleTime))
      let status = try engine.renderOffline(count, to: buffer)
      precondition(status == .success && buffer.frameLength == count)
      inspect(0)
    }
    let missing = submitted - first - seen.count
    print("FAIL pull=\(pull) pending=\(offered - submitted) offset=\(first) clock=\(clock) submitted=\(submitted) nextID=\(next) gapFrames=\(gap) missing=\(missing) duplicates=\(duplicate) backwards=\(backwards) invalid=\(invalid) trailing=\(silence)")
    exit(1)
  }

  private func render(_ engine: AVAudioEngine, _ reference: [Int16], from start: Int, to end: Int, submitted: Int? = nil, offered: Int? = nil) throws {
    let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 256)!
    precondition(start == engine.manualRenderingSampleTime && start < end)
    var offset = start * channels
    while offset < end * channels {
      // 只改变补写后首次跨界拉取，其余渲染仍按最多 256 帧分批。
      let crossing = offset == start * channels &&
          (start == 1151 - OfflineProbe.lead || start == 2184 - OfflineProbe.lead)
      let count = min(crossing ? OfflineProbe.pull : 256, end - offset / channels)
      let status = try engine.renderOffline(AVAudioFrameCount(count), to: buffer)
      precondition(status == .success && buffer.frameLength == count)
      for f in 0..<count {
        // 左右声道分别存非零低位与高位，按绝对帧号核验跨轮替换。
        let frame = offset / channels
        if OfflineProbe.cycles > 1 && frame >= 2184 {
          let left = buffer.floatChannelData![0][f] * 32768
          let right = buffer.floatChannelData![1][f] * 32768
          guard left >= 1, left <= 32767, right >= 1, right <= 32767,
                left.rounded() == left, right.rounded() == right,
                Int(right - 1) * 32767 + Int(left - 1) == frame else {
            print("FAIL absoluteFrame=\(frame) left=\(left) right=\(right)")
            exit(1)
          }
          offset += channels
          continue
        }
        for c in 0..<channels {
          let actual = buffer.floatChannelData![c][f]
          let expected = Float(reference[offset]) / 32768
          if actual != expected {
            precondition(reference.count >= 4608, "Invalid single-frame control")
            let limit = submitted ?? reference.count / channels
            try diagnose(engine, buffer, from: offset / channels, at: f,
                         submitted: limit, offered: offered ?? limit)
          }
          offset += 1
        }
      }
    }
  }
}

@main struct OfflineProbe {
  static let timing = ProcessInfo.processInfo.environment["OFFLINE_TIMING"] ?? "queue"
  static let replay = ProcessInfo.processInfo.environment["OFFLINE_REPLAY"] == "1"
  static let cycles = Int(ProcessInfo.processInfo.environment["OFFLINE_CYCLES"] ?? "1")!
  static let chunk = Int(ProcessInfo.processInfo.environment["OFFLINE_CHUNK"] ?? "0")!
  static let cancelTail = ProcessInfo.processInfo.environment["OFFLINE_CANCEL"] == "1"
  static var frames: Int { cancelTail ? 2183 : (chunk > 0 ? 3328 : 2304) }
  static let fragment = ProcessInfo.processInfo.environment["OFFLINE_FRAGMENT"] == "1"
  static let rate = Int(ProcessInfo.processInfo.environment["OFFLINE_RATE"] ?? "48000")!
  static let lead = Int(ProcessInfo.processInfo.environment["OFFLINE_LEAD"] ?? "1")!
  static let pull = Int(ProcessInfo.processInfo.environment["OFFLINE_PULL"] ?? "256")!

  static func main() throws {
    precondition([24000, 48000].contains(rate))
    precondition((1...256).contains(pull))
    let rounds = Int(ProcessInfo.processInfo.environment["OFFLINE_ROUNDS"] ?? "1")!
    precondition((1...1000).contains(rounds))
    let hold = ProcessInfo.processInfo.environment["OFFLINE_HOLD"] ?? "none"
    precondition(["none", "inline", "queued", "direct"].contains(hold))
    precondition(["queue", "sample", "prepare", "before", "after"].contains(timing))
    precondition(hold == "direct" || timing == "queue" ||
                 (hold == "none" && ["before", "after"].contains(timing)))
    precondition((1...1024).contains(lead) && (hold == "direct" || lead == 1))
    let refill = ProcessInfo.processInfo.environment["OFFLINE_REFILL"] == "1"
    precondition(chunk == 0 || ((1...480).contains(chunk) && refill && hold == "none" && timing == "queue"))
    precondition(cycles == 1 || ((2...100000).contains(cycles) && chunk > 0 && !cancelTail && rounds == 1))
    precondition(!replay || cycles == 2)
    precondition(!cancelTail || chunk > 0)
    precondition(!fragment || (refill && ["inline", "queued"].contains(hold)))
    let start = DispatchTime.now().uptimeNanoseconds
    func run(_ index: Int) {
      if index == rounds {
        let end = DispatchTime.now().uptimeNanoseconds
        print("PASS offline cancel=\(cancelTail) chunk=\(chunk) rate=\(rate) timing=\(timing) lead=\(lead) pull=\(pull) rounds=\(rounds) cycles=\(cycles) frames=\(frames + (cycles - 1) * 1144) split=1151 channels=2 truncatedInput silentFrames=1 refill=\(refill) hold=\(hold) start=\(start) end=\(end)")
        exit(0)
      }
      do {
        try compare(refill: refill, hold: hold) { run(index + 1) }
      } catch { fatalError("Offline setup failed: \(error)") }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10 + .seconds(rounds + cycles / 10)) {
      fatalError("Offline playback stalled")
    }
    if ProcessInfo.processInfo.environment["OFFLINE_CAPACITY"] == "1" {
      checkCapacity { run(0) }
    } else if ProcessInfo.processInfo.environment["OFFLINE_END_ROUTE"] == "1" {
      checkEnds(0, failures: 0) { run(0) }
    } else if ProcessInfo.processInfo.environment["OFFLINE_FIRST_PLAY"] == "1" {
      checkRoutes(0, failures: 0) { run(0) }
    } else if ProcessInfo.processInfo.environment["OFFLINE_NOTIFY"] == "1" {
      checkCommands(0, failures: 0) { run(0) }
    } else { run(0) }
    dispatchMain()
  }

  static func checkCapacity(_ done: @escaping () -> Void) {
    var paused = config
    paused["startPaused"] = true
    let output = PcmOutput(generation: 9, config: paused) { event in
      precondition(event["state"] as? String != "failed")
    }
    try! output.openOffline()
    func submit(_ index: Int) {
      output.call("write", bytes: Data(count: 576 * 4)) { error in
        precondition(error == nil)
        output.call("markPcm", bytes: nil) { error in
          if index < 4 && error == nil { submit(index + 1); return }
          let code = (error as? FlutterError)?.code
          let ok = index == 4 && code == "invalidInput"
          print("\(ok ? "PASS" : "FAIL") paused PCM rejected mark=\(index) code=\(code ?? "-")")
          output.close {
            output.inspectTail(closed: true)
            if !ok { exit(1) }
            done()
          }
        }
      }
    }
    submit(1)
  }

  static func checkEnds(_ index: Int, failures: Int, done: @escaping () -> Void) {
    let modes = ["device", "rate", "channels", "read", "engine", "stable"]
    guard index < 2 * modes.count else {
      if failures > 0 { exit(1) }
      done()
      return
    }
    let boundary = index < modes.count
    let mode = modes[index % modes.count]
    let device = FakeProperties()
    var output: PcmOutput!
    var terminal = false
    var progress = false
    output = PcmOutput(generation: Int64(40 + index), config: config) { event in
      let state = event["state"] as! String
      let position = event["positionUs"] as! Int64
      if state != "failed" && position > 0 { progress = true }
      guard state == "failed" || state == "completed" || (boundary && progress) else { return }
      precondition(!terminal)
      terminal = true
      let error = event["errorCode"] as? String
      let ok = mode == "stable" ? (position == 600 * 1000000 / Int64(rate) && state == (boundary ? "playing" : "completed")) :
          state == "failed" && error == (mode == "read" ? "nativeFailure" : "routeChanged") &&
          (!boundary || !progress)
      print("\(ok ? "PASS" : "FAIL") boundary=\(boundary) mode=\(mode) state=\(state) us=\(position) error=\(error ?? "-")")
      fflush(stdout)
      output.close {
        output.inspectTail(closed: true)
        precondition(device.removes == 1 && device.formatRemoves == 2)
        output = nil
        checkEnds(index + 1, failures: failures + (ok ? 0 : 1), done: done)
      }
    }
    try! output.openOffline(device)
    let bytes = Data(count: 600 * 4)
    output.call("write", bytes: bytes) { error in
      precondition(error == nil)
      output.call(boundary ? "markPcm" : "endInput", bytes: nil) { error in
        precondition(error == nil)
        if boundary {
          output.call("write", bytes: bytes) { result in
            precondition(result == nil)
            output.consumeEnd(mode, device: device, boundary: true)
          }
        } else {
          output.consumeEnd(mode, device: device, boundary: false)
        }
      }
    }
  }

  static func checkRoutes(_ index: Int, failures: Int, done: @escaping () -> Void) {
    let modes = ["device", "rate", "channels", "read", "engine", "stable"]
    guard index < modes.count else {
      if failures > 0 { exit(1) }
      done()
      return
    }
    let mode = modes[index]
    var errors = [String]()
    let output = PcmOutput(generation: Int64(20 + index), config: config) { event in
      if let error = event["errorCode"] as? String { errors.append(error) }
    }
    let device = FakeProperties()
    try! output.openOffline(device)
    output.checkFirstPlay(mode, device: device) { valid in
      let expected = mode == "stable" ? [] : [mode == "read" ? "nativeFailure" : "routeChanged"]
      let ok = valid && errors == expected
      print("\(ok ? "PASS" : "FAIL") first play \(mode) beforeNotification=\(valid) errors=\(errors)")
      checkRoutes(index + 1, failures: failures + (ok ? 0 : 1), done: done)
    }
  }

  static func checkCommands(_ index: Int, failures: Int, done: @escaping () -> Void) {
    let methods = ["write", "writeDecoded", "markPcm", "endInput", "tick"]
    guard index < methods.count else {
      if failures > 0 { exit(1) }
      done()
      return
    }
    let method = methods[index]
    var trace = [String]()
    let output = PcmOutput(generation: Int64(index + 10), config: config) { event in
      let state = event["state"] as! String
      trace.append(state + "/" + (event["errorCode"] as? String ?? "-"))
    }
    try! output.openOffline()
    output.notifyBeforeCommand(method) { value in
      trace.append("reply/" + ((value as? FlutterError)?.code ?? "ok"))
      output.close {
        output.inspectTail(closed: true)
        let ok = trace == ["failed/routeChanged", "reply/routeChanged"]
        print("\(ok ? "PASS" : "FAIL") queued \(method) \(trace)")
        checkCommands(index + 1, failures: failures + (ok ? 0 : 1), done: done)
      }
    }
  }

  static var config: [String: Any] {
    [
      "input": ["sampleRate": rate, "channels": 2],
      "buffers": ["inputCapacityBytes": 5001, "decodedCapacityUs": 500000,
                  "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000,
                  "maxWriteBytes": 5001]]
  }

  static func compare(refill: Bool, hold: String, _ done: @escaping () -> Void) throws {
    let output = PcmOutput(generation: 1, config: config) { event in
      if event["state"] as? String == "failed" { fatalError("\(event)") }
    }
    try output.openOffline()
    // 取非整块边界。第二段在环尾跨半帧，两声道采用相反的非零编号。
    let reference = (1...max(2304, frames)).flatMap { [Int16($0), -Int16($0)] }
    let samples = reference.withUnsafeBytes { Data($0) }
    let data = samples.prefix(2304 * 4)
    let split = 1151 * 4
    enum Step {
      case write(Data)
      case numbered(Range<Int>)
      case mark
      case render(Int)
      case heldTail(Int)
      case inspect
      case release
    }
    func numberedCycle(_ base: Int) -> Data {
      var values = [Int16]()
      values.reserveCapacity(1144 * 2)
      for frame in (2184 + base)..<(3328 + base) {
        values.append(Int16(frame % 32767 + 1))
        values.append(Int16(frame / 32767 + 1))
      }
      return values.withUnsafeBytes { Data($0) }
    }
    var block = cycles > 1 ? numberedCycle(0) : Data()
    var repeatAt = 0
    var base = 0
    var steps: [Step] = [.write(data.prefix(split)), .mark]
    if refill { steps.append(.render(1024)) }
    steps.append(.write(data.subdata(in: split..<(split + 3))))
    if refill {
      // 首段仅余一帧时补齐第二段主体，再在主体最后一帧前交付短尾。
      let tail = 2304 - 120
      steps += [.render(1150), .write(data.subdata(in: (split + 3)..<(tail * 4)))]
      if hold != "none" {
        steps.append(.heldTail(tail))
        if hold == "queued" { steps.append(.render(2303)) }
      } else if chunk > 0 {
        // 保持渲染时钟不动，逐个等待真实写入回执，允许渲染回调入队。
        steps.append(.render(tail - 1))
        repeatAt = steps.count
        for i in stride(from: tail * 4, to: data.count, by: chunk) {
          let end = min(i + chunk, data.count)
          steps.append(cycles > 1 ? .numbered((i - tail * 4)..<(end - tail * 4))
                                  : .write(data.subdata(in: i..<end)))
        }
        steps.append(.inspect)
        if !cancelTail {
          let body: Step = cycles > 1 ? .numbered(480..<block.count) : .write(samples.suffix(from: data.count))
          steps += [.mark, body, .render(2816), .release, .render(frames)]
        }
      } else {
        steps += [.render(tail - 1), .write(data.suffix(from: tail * 4)), .render(2303)]
      }
    } else {
      steps.append(.write(data.suffix(from: split + 3)))
    }
    if chunk == 0 { steps += [.mark, .render(2304)] }
    var cursor = 0
    func step(_ index: Int, _ error: Any?) {
      if let error = error { fatalError("\(error)") }
      if index < steps.count {
        let next: FlutterResult = { step(index + 1, $0) }
        switch steps[index] {
        case .numbered(let range):
          output.call("write", bytes: block.subdata(in: range), result: next)
        case .write(let bytes):
          if timing == "before" && (cursor == 1150 || cursor == 2183) {
            Thread.sleep(forTimeInterval: 0.001)
          }
          output.call("write", bytes: bytes, result: next)
        case .mark: output.call("markPcm", bytes: nil, result: next)
        case .release: output.awaitTailRelease(Int64(base), next)
        case .inspect:
          output.inspectTail(closed: false, base: Int64(base))
          next(nil)
        case .heldTail(let tail):
          do {
            try output.heldTail(reference, from: cursor, tail: tail,
                                bytes: data.suffix(from: tail * 4), inline: hold == "inline")
          } catch { fatalError("Held tail failed: \(error)") }
          cursor = hold == "inline" ? 2303 : tail - 1
          next(nil)
        case .render(let target):
          // 复用同一组步骤，下一轮从后继主体仅剩一帧处继续。
          let again = target == 3328 && base / 1144 + 1 < cycles
          let end = base + target - (again ? 1 : 0)
          do {
            try output.compareOffline(reference, from: cursor, to: end)
          } catch { fatalError("Offline rendering failed: \(error)") }
          cursor = end
          if again {
            base += 1144
            if !replay { block = numberedCycle(base) }
            step(repeatAt, nil)
          } else { next(nil) }
        }
        return
      }
      output.close {
        if chunk > 0 { output.inspectTail(closed: true) }
        let bad = PcmOutput(generation: 2, config: config) { _ in }
        // 负对照。只提供第二帧的前三个字节，拉取两帧时末帧必须静音。
        do {
          try bad.openOffline()
        } catch { fatalError("Control setup failed: \(error)") }
        bad.call("write", bytes: data.prefix(4)) { result in
          precondition(result == nil)
          bad.call("markPcm", bytes: nil) { mark in
            precondition(mark == nil)
            bad.call("write", bytes: data.subdata(in: 4..<7)) { partial in
              precondition(partial == nil)
              do {
                try bad.compareOffline([1, -1, 0, 0], from: 0, to: 2)
              } catch { fatalError("Control rendering failed: \(error)") }
              bad.call("endInput", bytes: nil) { error in
                precondition((error as? FlutterError)?.code == "truncatedInput")
                bad.close(done)
              }
            }
          }
        }
      }
    }
    if hold == "direct" {
      try output.compareDirect(reference)
      step(steps.count, nil)
    } else {
      step(0, nil)
    }
  }
}
