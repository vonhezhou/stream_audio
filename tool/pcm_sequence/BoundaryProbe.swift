
// Compiled in the same file as PcmOutput by check_macos.sh, without shipping
// a recording hook in the plugin. Only the generated fixture audio is captured.
extension PcmOutput {
  #if MP3_EXPORT_PROBE
  // 在写入之后排入同一串行队列，确认已部分接收且未渲染，无需猜测等待时间。
  func probeBlocked(_ done: @escaping () -> Void) {
    queue.async { [self] in
      precondition(paused && rendered == 0 && scheduled == decoded && decoded == 4800)
      precondition(pending != nil && pendingOffset == decoded * frame)
      DispatchQueue.main.async(execute: done)
    }
  }
  #endif
  #if TAIL_PROBE
  func reportTailBuffers() {
    queue.sync {
      precondition(scheduledBuffers == 0 && scheduled == 0 && size == 0)
      print("TAIL peakBuffers=\(peakScheduledBuffers) flushRequests=\(tailFlushRequests)")
    }
  }
  #endif
  // 单独延后定时任务，渲染回调和串行控制队列仍照常执行。
  func delayFirstTick(_ milliseconds: Int) {
    queue.sync {
      precondition(paused && rendered == 0)
      timer!.schedule(deadline: .now() + .milliseconds(milliseconds), repeating: .milliseconds(10))
    }
  }

  func checkTailDuringStall(frames: Int) {
    dispatchPrecondition(condition: .onQueue(.main))
    let start = ProcessInfo.processInfo.systemUptime
    Thread.sleep(forTimeInterval: 0.250)
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    queue.sync {
      precondition(rendered == Int64(frames) && scheduled == 0 && scheduledBuffers == 0 && size == 0 && !running)
      print("PASS main queue held for \(elapsed) s, rendered \(rendered) before event delivery")
    }
  }

  func probeTap(_ capture: Capture) {
    #if DECODED_PROBE
    // 在采集点之后静音，保留播放节点的原始波形。
    engine!.mainMixerNode.outputVolume = 0
    #endif
    node!.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      capture.append(buffer)
    }
  }
}

final class Capture {
  private let lock = NSLock()
  private var values: [Float] = []
  func append(_ buffer: AVAudioPCMBuffer) {
    lock.lock(); defer { lock.unlock() }
    values.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
  }
  func check(_ reference: [Int16], split: Int, entire: Bool = false, silentTail: Int = 0) {
    lock.lock(); defer { lock.unlock() }
    let expected = reference.map { Float($0) / 32768 }
    guard let actual = values.firstIndex(where: { $0 != 0 }),
          let signal = expected.firstIndex(where: { $0 != 0 }) else { fatalError("No signal") }
    let offset = actual - signal
    precondition(offset >= 0, "Missing leading samples")
    let range = entire ? 0..<expected.count : (split - 6000)..<(split + 6000)
    precondition(values.count >= offset + range.upperBound, "Incomplete node capture")
    for i in range {
      guard values[offset + i] == expected[i] else {
        let zeros = values[(offset + i)...].prefix { $0 == 0 }.count
        let shifted = values.dropFirst(offset + i + zeros).starts(with: expected[i...])
        fatalError("Unexpected sample at frame \(i), zeros=\(zeros), matching suffix=\(shifted)")
      }
    }
    if silentTail > 0 {
      let end = offset + expected.count
      precondition(values.count >= end + silentTail, "Incomplete trailing silence")
      precondition(values[end...].allSatisfy { $0 == 0 }, "Unexpected audio after end marker")
    }
    print("PASS player node: \(range.count) exact samples, split=\(split), leading frames=\(offset)")
  }
}

#if !DECODED_PROBE
@main
enum BoundaryProbe {
  // 前段可选 200 ms 普通写入或带标记的独立请求，最后 5 ms 始终不封口。
  static func checkTail() {
    let marked = CommandLine.arguments.contains("--marked")
    let duringPlayback = CommandLine.arguments.contains("--running")
    let split = marked ? (duringPlayback ? 1200 : 24) : 4800
    let frames = split + 120
    let duration = Int64(frames * 1000000 / 24000)
    let reference = (0..<frames).map { i in Int16(1 + i % 997) }
    let capture = Capture()
    let config: [String: Any] = [
      "input": ["sampleRate": 24000, "channels": 1], "startPaused": true,
      "buffers": ["inputCapacityBytes": 262144, "decodedCapacityUs": 500000,
        "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000, "maxWriteBytes": 65536]]
    var output: PcmOutput!
    var recovered = false
    var crossed = false
    output = PcmOutput(generation: 1, config: config) { event in
      let state = event["state"] as! String
      let position = event["positionUs"] as! Int64
      if state == "failed" { fatalError("\(event)") }
      if marked && position == duration - 5000 {
        precondition(state == "playing" && !crossed)
        crossed = true
      }
      if state == "buffering" && position > 0 {
        precondition(crossed == marked)
        precondition(!recovered && position == duration)
        recovered = true
        #if TAIL_PROBE
        output.reportTailBuffers()
        #endif
        // 继续运行节点，让 tap 交出包含短尾的最后一块。
        output.call("write", bytes: Data(count: 9600)) { error in
          precondition(error == nil)
          output.call("endInput", bytes: nil) { error in precondition(error == nil) }
        }
      }
      if state == "completed" {
        precondition(recovered && position == duration + 200000)
        capture.check(reference, split: split, entire: true)
        exit(0)
      }
    }
    var steps: [(String, Data?)] = [
      ("write", Array(reference.prefix(split)).withUnsafeBytes { Data($0) })]
    if marked { steps.append(("markPcm", nil)) }
    if duringPlayback { steps.append(("resume", nil)) }
    let tail = Array(reference.suffix(120)).withUnsafeBytes { Data($0) }
    let args = CommandLine.arguments
    let chunk = args.firstIndex(of: "--chunk").map { Int(args[$0 + 1])! } ?? tail.count
    precondition((1...tail.count).contains(chunk))
    for start in stride(from: 0, to: tail.count, by: chunk) {
      steps.append(("write", tail.subdata(in: start..<min(start + chunk, tail.count))))
    }
    if !duringPlayback { steps.append(("resume", nil)) }
    func step(_ index: Int, _ error: Any?) {
      precondition(error == nil)
      if index == 0 { output.probeTap(capture) }
      if index < steps.count {
        if steps[index].0 == "resume" && CommandLine.arguments.contains("--late-tick") {
          output.delayFirstTick(marked ? 100 : 300)
        }
        output.call(steps[index].0, bytes: steps[index].1) { step(index + 1, $0) }
      } else if CommandLine.arguments.contains("--stall") {
        output.checkTailDuringStall(frames: frames)
      }
    }
    output.open { step(0, $0) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("Short tail timed out") }
  }

  static func main() {
    if CommandLine.arguments.contains("--tail") {
      checkTail()
      dispatchMain()
    }
    let reference = (0..<36000).map { i in Int16(800 * sin(Double(i + 1) * 0.1051)) }
    let split = 14513
    let capture = Capture()
    let config: [String: Any] = [
      "input": ["sampleRate": 24000, "channels": 1], "startPaused": true,
      "buffers": ["inputCapacityBytes": 262144, "decodedCapacityUs": 500000,
        "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000, "maxWriteBytes": 65536]]
    let output = PcmOutput(generation: 1, config: config) { event in
      if event["state"] as? String == "failed" { fatalError("\(event)") }
      if event["state"] as? String == "completed" {
        capture.check(reference, split: split)
        exit(0)
      }
    }
    let steps: [(String, Data?)] = [
      ("write", Array(reference[..<split]).withUnsafeBytes { Data($0) }), ("markPcm",nil),
      ("write", Array(reference[split...]).withUnsafeBytes { Data($0) }), ("markPcm",nil),
      ("resume",nil), ("endInput",nil)]
    func step(_ index: Int, _ error: Any?) {
      if let error = error { fatalError("\(error)") }
      if index == 0 { output.probeTap(capture) }
      if index < steps.count {
        output.call(steps[index].0, bytes: steps[index].1) { step(index + 1, $0) }
      }
    }
    output.open { step(0, $0) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("Probe timed out") }
    dispatchMain()
  }
}
#endif
