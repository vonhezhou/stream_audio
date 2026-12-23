
// 由 check_macos.sh 仅在测试副本中插入控制队列计时。主线程独立记录收到进度的时间。
enum RouteTiming {
  static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
  typealias Check = (UInt64, UInt64, [UInt64])
  static var checks = [Check]()
  static var calls = [UInt64]()
  static func save(_ start: UInt64, _ end: UInt64) {
    checks.append((start, end, calls))
  }
  static var writes = [UInt64]()
}

extension PcmOutput {
  func prepareTiming(_ capture: Capture, fake: Bool) throws {
    try queue.sync {
      if fake {
        let device = FakeProperties()
        device.sampleRate = 48000
        device.channels = [2]
        device.recordFormatReads = false
        routeObserver?.stop()
        try observeDefaultOutput(device)
      }
      precondition(routeObserver!.fullySubscribed)
      probeTap(capture)
    }
  }

  func timingSnapshot() -> ([RouteTiming.Check], [UInt64]) {
    queue.sync { (RouteTiming.checks, RouteTiming.writes) }
  }
}

@main final class RouteTimingProbe {
  let count = CommandLine.arguments.contains("--long") ? 9600 : 300
  let frames = 576
  let delay = CommandLine.arguments.contains("--late")
  let depth = CommandLine.arguments.contains("--third") ? 3 : 2
  var holds = [UInt64]()
  let capture = Capture()
  var output: PcmOutput!
  var sent = 0
  var writing = false
  var received = [UInt64]()
  var empty = 0
  lazy var reference = (0..<(frames * count)).map { Int16(1 + $0 % 32000) }

  static func main() {
    let probe = RouteTimingProbe()
    precondition(probe.depth == 2 || probe.delay)
    let timeout = 12 * probe.count / 1000 + 12
    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeout)) { fatalError("Playback stalled") }
    probe.start()
    dispatchMain()
  }

  func start() {
    let config: [String: Any] = [
      "input": ["sampleRate": 48000, "channels": 1], "startPaused": true,
      "buffers": ["inputCapacityBytes": 262144, "decodedCapacityUs": 500000,
        "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000, "maxWriteBytes": 65536]]
    output = PcmOutput(generation: 1, config: config) { [self] event in
      let state = event["state"] as! String
      let us = event["positionUs"] as! Int64
      if state == "failed" { fatalError("\(event)") }
      if state == "completed" { report(); return }
      guard us > 0 && us <= Int64(count * 12000) else { return }
      precondition(us % 12000 == 0)
      if us == Int64(received.count * 12000) { return }
      precondition(us == Int64((received.count + 1) * 12000))
      received.append(RouteTiming.now())
      if delay && received.count % 50 == 25 {
        let start = RouteTiming.now()
        if CommandLine.arguments.contains("--busy") {
          // 对照系统休眠超时。只阻塞测试生产者，实际停顿仍逐次记录。
          while RouteTiming.now() - start < 16_000_000 {}
        } else {
          Thread.sleep(forTimeInterval: 0.016)
        }
        holds.append(RouteTiming.now() - start)
      }
      if state == "buffering" && received.count < count { empty += 1 }
      submit()
    }
    output.open { [self] error in
      precondition(error == nil)
      try! output.prepareTiming(capture, fake: CommandLine.arguments.contains("--fake"))
      submit()
    }
  }

  func submit() {
    guard !writing && sent <= count && sent < received.count + depth else { return }
    writing = true
    let tail = sent == count
    let data = tail ? Data(count: 9600 * 2) : reference.withUnsafeBytes {
      Data($0[(sent * frames * 2)..<((sent + 1) * frames * 2)])
    }
    sent += 1
    output.call("write", bytes: data) { [self] error in
      precondition(error == nil)
      output.call(tail ? "endInput" : "markPcm", bytes: nil) { [self] error in
        precondition(error == nil)
        writing = false
        if sent == depth { output.call("resume", bytes: nil) { precondition($0 == nil) } }
        submit()
      }
    }
  }

  func report() {
    let (checks, writes) = output.timingSnapshot()
    precondition(received.count == count && checks.count == count && writes.count >= count)
    if delay {
      precondition(holds.count == count / 50)
      print("depth=\(depth) marks=\(checks.count) empty=\(empty) holdsNs=\(holds)")
      let continuous = capture.checkJoins(reference)
      exit(continuous && empty == 0 ? 0 : 1)
    }
    let fake = CommandLine.arguments.contains("--fake")
    precondition(checks.allSatisfy { $0.2.count == (fake ? 0 : 4) })
    let header = "boundary,checkNs,mainNs,submitNs,startNs"
    print(fake ? header : header + ",deviceNs,rateNs,sizeNs,layoutNs")
    for i in 0..<(count - 2) {
      let (start, end, calls) = checks[i]
      let extra = calls.map { ",\($0)" }.joined()
      print("\(i + 1),\(end - start),\(received[i] - end),\(writes[i + 2] - received[i]),\(start)\(extra)")
    }
    print("checks=\(checks.count) empty=\(empty)")
    fflush(stdout)
    capture.check(reference, split: frames, entire: true)
    exit(empty == 0 ? 0 : 1)
  }
}

// 仅用于非零帧号信号。保留插入静音的准确位置，任何内部静音仍使测试失败。
extension Capture {
  func checkJoins(_ reference: [Int16]) -> Bool {
    lock.lock(); defer { lock.unlock() }
    var index = 0
    var zeros = 0
    var gaps = 0
    for value in values {
      if value == 0 {
        if index > 0 { zeros += 1 }
        continue
      }
      if zeros > 0 {
        print("gapBefore=\(index) frames=\(zeros)")
        gaps += 1
        zeros = 0
      }
      precondition(index < reference.count && value == Float(reference[index]) / 32768)
      index += 1
    }
    precondition(index == reference.count)
    print("matched=\(index) gaps=\(gaps)")
    return gaps == 0
  }
}
