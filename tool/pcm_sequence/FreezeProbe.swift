// 与 PcmOutput.swift 合并编译。只在静音标记构建测量冻结位置与恢复后的源帧次序。
extension NodeClockCapture {
  fileprivate func measuredEnd() -> (end: Int, tail: Int, repeated: Int, silence: Int) {
    lock.lock(); defer { lock.unlock() }
    precondition(!overflow && buffers == rows.count)
    var end = 0, tail = 0, repeated = 0
    var nextSample: Int?
    var previousEnd: Int?
    var silence = 0
    let mode = CommandLine.arguments[1]
    let continuous = mode.hasSuffix("Chain12") || mode.hasSuffix("Chain24") || mode == "warmPair12"
    for line in rows {
      let fields = line.split(separator: " ")
      let count = Int(fields[3])!
      let sample = Int(fields[1])!
      if let nextSample = nextSample { precondition(sample == nextSample, "Incomplete node capture") }
      nextSample = sample + count
      tail += count
      for run in fields.dropFirst(4) {
        let parts = run.split(separator: ":").map { Int($0)! }
        precondition(parts[1] <= end, "Missing node tags")
        // 首次补写前有计划内断供。此后核对节点采样位置，源标签连续也可能夹有静音。
        if continuous, end > 2400, let previousEnd = previousEnd {
          silence += sample + parts[0] - previousEnd
        }
        previousEnd = sample + parts[0] + parts[2]
        repeated += end - parts[1]
        end = parts[1] + parts[2]
        tail = count - parts[0] - parts[2]
      }
    }
    return (end, tail, repeated, silence)
  }
}

extension PcmOutput {
  func verifyRing() {
    queue.async { [self] in
      // 保留三个旧字节，首轮跨环尾写满。消费四字节后从原偏移接纳余下两字节。
      head = capacity - 6
      size = 3
      ring[head] = 11; ring[head + 1] = 12; ring[head + 2] = 13
      let data = Data((0..<(capacity - 1)).map { UInt8(truncatingIfNeeded: $0) })
      pending = (data, { result in precondition(result == nil) })
      admit()
      precondition(size == capacity && pendingOffset == capacity - 3 && pending != nil)
      precondition(Array(ring[head..<(head + 3)]) == [11, 12, 13])
      admit()
      precondition(pendingOffset == capacity - 3 && totalBytes == Int64(capacity - 3))
      head += 4; size -= 4
      admit()
      precondition(size == capacity - 2 && pending == nil && pendingOffset == 0)
      precondition(totalBytes == Int64(data.count))
      for i in 0..<size { precondition(ring[(head + i) % capacity] == data[i + 1]) }
      print("RING wrapped and resumed")
      exit(0)
    }
  }

  // 仅在探针的串行控制队列中等待下一次渲染，检查取样前后的竞态。
  func probePauseRace(_ before: Int64) {
    for _ in 0..<50 {
      if let sample = playerClock(), sample > before { return }
      Thread.sleep(forTimeInterval: 0.001)
    }
    fatalError("No render cycle during pause")
  }

  func probeRefill(_ sample: Int64, before: Bool) {
    let mode = CommandLine.arguments[1]
    guard (before && mode.hasPrefix("warmStale")) || mode.hasPrefix("warmBoth") || mode.hasPrefix(before ? "warmCross" : "warmLate") else { return }
    // 双侧延迟的第二次等待要从提交后的当前周期开始，不能沿用提交前的旧时钟。
    guard let start = mode.hasPrefix("warmBoth") && !before ? playerClock() : sample else { fatalError("Missing refill clock") }
    for _ in 0..<50 {
      if let now = playerClock(), now > start {
        writeSequenceTiming("REFILL_CLOCK \(start) \(now)\n")
        return
      }
      Thread.sleep(forTimeInterval: 0.001)
    }
    fatalError("No render cycle during refill")
  }

  // 在有背压写入时重复暂停。每次都检查调度账本，避免最终清理掩盖重复归还。
  func verifyPaused(_ done: @escaping () -> Void) {
    queue.async { [self] in
      precondition(paused && !running && scheduled > 0 && scheduled + size / frame <= decoded)
      var end = rendered
      for start in queuedBuffers.keys.sorted() {
        precondition(start == end)
        end += Int64(queuedBuffers[start]!.frameLength)
      }
      precondition(end == rendered + Int64(scheduled))
      DispatchQueue.main.async { done() }
    }
  }

  func verifyCycles(_ cycles: Int) {
    queue.async { [self] in
      let (end, _, repeated, _) = nodeClock.measuredEnd()
      writeSequenceTiming("CYCLES \(cycles) \(scheduleRevision) \(end) \(repeated)\n")
      precondition(closed && drain == .confirmed && rendered == 1440000 && end == 1440000)
      precondition(cycles == 240 && scheduleRevision > 0 && scheduleRevision <= cycles)
      exit(repeated == 0 ? 0 : 1)
    }
  }

  func verifyDrain() {
    queue.async { [self] in
      let (end, _, repeated, _) = nodeClock.measuredEnd()
      writeSequenceTiming("DRAIN \(end) \(repeated) \(scheduleRevision)\n")
      precondition(closed && scheduled == 0 && scheduledBuffers == 0 && queuedBuffers.isEmpty)
      let expected = rate * 3 / 5
      precondition(rendered == expected && drain == .confirmed && boundaries.isEmpty)
      exit(end == expected && repeated == 0 && scheduleRevision == 2 ? 0 : 1)
    }
  }

  func verifyFreeze(_ mode: String, _ ms: Int, _ done: @escaping (Bool) -> Void) {
    call("freezePcm", bytes: nil) { value in
      let frozen = value as! Int64
      // 等 tap 交付包含暂停点的末块。观察期不计入冻结调用耗时。
      self.queue.asyncAfter(deadline: .now() + .milliseconds(250)) {
        let (end, tail, repeated, silence) = self.nodeClock.measuredEnd()
        if mode.hasSuffix("Chain12") || mode.hasSuffix("Chain24") || mode == "warmPair12" {
          writeSequenceTiming("CHAIN_SILENCE \(mode) \(ms) \(silence)\n")
        }
        precondition(self.paused && !self.running && end > 0 && end < 24000 && tail > 0)
        writeSequenceTiming("FREEZE \(mode) \(ms) \(frozen) \(self.rendered) \(end) \(repeated)\n")
        // 取样到暂停之间可能再渲染一个周期，但不能跳过未消费的内容。
        if mode.hasPrefix("warm") { precondition(self.warmStarts == 1) }
        if mode == "warmCross" || mode == "warmLate" || mode == "warmBoth" || mode == "warmStale" { precondition(self.clockOrigin > 0) }
        let tolerance = 512
        if mode == "warmPair12" {
          writeSequenceTiming("PAIR \(self.pairFrames)\n")
          precondition(end == 3360 && self.pairFrames == [576], "Split short successor")
        }
        let valid = silence == 0 && frozen <= end && frozen > 0 && end - Int(frozen) <= tolerance && repeated == 0
        self.close { done(valid) }
      }
    }
  }
}

@main
struct FreezeProbe {
  static func run(_ mode: String, _ times: ArraySlice<Int>, _ valid: Bool) {
    guard let ms = times.first else { exit(valid ? 0 : 1) }
    let channels = mode == "stereo" ? 2 : 1
    let config: [String: Any] = [
      "input": ["sampleRate": 48000 / channels, "channels": channels], "startPaused": true,
      "buffers": ["inputCapacityBytes": 65536, "decodedCapacityUs": 500000,
        "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000, "maxWriteBytes": 65536]]
    var output: PcmOutput!
    var started = false
    let gap = mode.hasPrefix("gap") || mode.hasPrefix("warm")
    output = PcmOutput(generation: 1, config: config) { event in
      let state = event["state"] as! String
      precondition(state != "failed")
      if mode == "drain" || mode == "stereo" {
        if state == "completed" {
          precondition(event["positionUs"] as? Int64 == 600000)
          output.verifyDrain()
        }
        if state == "draining" && !started {
          started = true
          func cycle(_ delay: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) {
              send("pause", 0) {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
                  send("resume", 0) { if delay == 175 { cycle(130) } }
                }
              }
            }
          }
          cycle(175)
        }
        return
      }
      if gap {
        if state == "buffering" && !started && event["positionUs"] as? Int64 == 50000 {
          started = true
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(mode.hasPrefix("warm") ? 20 : 150)) {
            if mode == "warmPair12" {
              // 8 ms 后已有完整 12 ms，旧实现会先提交 128 帧，将剩余 448 帧留到封口或回调。
              send("write", 768) {
                send("markPcm", 0) {
                  send("write", 1152) { send("markPcm", 0) { scheduleFreeze() } }
                }
              }
              return
            }
            let chain = mode.contains("Chain")
            let shortMs = mode.hasSuffix("Chain12") ? 12 : mode.hasSuffix("Chain24") ? 24 : 70
            send("write", chain || mode.contains("Short") ? shortMs * 96 : 48000) {
              send("markPcm", 0) {
                if chain {
                  send("write", 48000) { send("markPcm", 0) { scheduleFreeze() } }
                } else { scheduleFreeze() }
              }
            }
          }
        }
        return
      }
      if state == "playing" && !started {
        started = true
        if mode == "streamed" {
          send("write", 28800) {
            send("markPcm", 0) { send("write", 9600) { send("markPcm", 0) {} } }
          }
        }
        scheduleFreeze()
      }
    }
    if mode == "ring" { output.verifyRing(); return }
    func scheduleFreeze() {
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms)) {
        func freeze() {
          output.verifyFreeze(mode, ms) { ok in
            output = nil
            run(mode, times.dropFirst(), valid && ok)
          }
        }
        if mode == "direct" || mode == "streamed" || (gap && !mode.hasSuffix("Resume")) {
          freeze(); return
        }
        send("pause", 0) {
          DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) {
            if mode == "paused" { freeze(); return }
            send("resume", 0) {
              DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(mode.contains("Early") ? 130 : 75)) { freeze() }
            }
          }
        }
      }
    }
    func send(_ method: String, _ bytes: Int, _ done: @escaping () -> Void) {
      output.call(method, bytes: bytes > 0 ? Data(count: bytes) : nil) { result in
        precondition(result == nil)
        done()
      }
    }
    output.open { result in
      precondition(result == nil)
      if gap {
        send("write", 4800) { send("markPcm", 0) { send("resume", 0) {} } }
        return
      }
      if mode == "streamed" {
        send("write", 19200) { send("resume", 0) {} }
        return
      }
      send("write", 48000) {
        send("markPcm", 0) {
          send("write", 9600) {
            send("markPcm", 0) {
              if mode == "drain" || mode == "stereo" { send("endInput", 0) { send("resume", 0) {} } }
              else { send("resume", 0) {} }
            }
          }
        }
      }
    }
  }

  static func stress() {
    let config: [String: Any] = [
      "input": ["sampleRate": 48000, "channels": 1], "boundedDecodedInput": true,
      "buffers": ["inputCapacityBytes": 65536, "decodedCapacityUs": 500000,
        "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000, "maxWriteBytes": 65536]]
    var output: PcmOutput!
    var cycles = 0, writes = 0
    var position: Int64 = 0
    var started = false
    func cycle() {
      guard cycles < 240 else { return }
      let delay = 72 + cycles * 13 % 41
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) {
        output.call("pause", bytes: nil) { result in
          precondition(result == nil)
          output.verifyPaused {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(25)) {
              output.call("resume", bytes: nil) { result in
                precondition(result == nil)
                cycles += 1
                cycle()
              }
            }
          }
        }
      }
    }
    func write() {
      if writes == 60 {
        output.call("endInput", bytes: nil) { precondition($0 == nil) }
        return
      }
      output.call("writeDecoded", bytes: Data(count: 48000)) { result in
        precondition(result == nil)
        writes += 1
        write()
      }
    }
    output = PcmOutput(generation: 1, config: config) { event in
      let state = event["state"] as! String
      let next = event["positionUs"] as! Int64
      precondition(next >= position && state != "failed" && !(started && state == "buffering"))
      position = next
      if state == "playing" && !started { started = true; cycle() }
      if state == "completed" {
        precondition(position == 30000000 && writes == 60)
        output.verifyCycles(cycles)
      }
    }
    output.open { result in precondition(result == nil); write() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { fatalError("Cycles timed out") }
    dispatchMain()
  }

  static func main() {
    if CommandLine.arguments[1] == "cycles" { stress(); return }
    let mode = CommandLine.arguments[1]
    precondition(["ring", "pauseLate", "pauseRace", "direct", "paused", "resumed", "drain", "gap", "gapResume", "warm", "warmResume", "warmCross", "warmCrossResume", "warmLate", "warmLateResume", "warmBoth", "warmBothResume", "warmStale", "warmStaleResume",
      "warmShort", "warmShortResume", "warmStaleShort", "warmStaleShortResume",
      "warmLateShort", "warmLateShortResume", "warmStaleChain", "warmLateChainResume",
      "warmStaleChainEarlyResume", "warmLateChainEarlyResume", "warmLateChainPairResume",
      "warmPair12", "warmChain12", "warmStaleChain12", "warmLateChain12",
      "warmChain24", "warmStaleChain24", "warmLateChain24", "streamed", "stereo"].contains(mode))
    let times = mode == "warmPair12" ? [45] : (mode.contains("Short") || mode.contains("Early")) ? [4, 15, 27, 39, 51] : (mode == "pauseRace" || mode == "pauseLate") ? [123, 158, 175, 205] : mode == "streamed" ? [315, 337, 349, 361, 376, 397] :
      (mode.hasPrefix("gap") || mode.hasPrefix("warm")) ? [123, 158, 175, 205] : [111, 123, 137, 149, 158, 175, 186, 199, 205, 224, 239, 247]
    run(mode, times[...], true)
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { fatalError("Freeze timed out") }
    dispatchMain()
  }
}
