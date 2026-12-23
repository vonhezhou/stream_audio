// 与 PcmOutput.swift 合并编译，直接检查未封口的后继是否被提前调度。
extension PcmOutput {
  func inspectRecovery(_ mode: String, _ done: @escaping () -> Void) {
    queue.async { [self] in
      precondition(rendered == 576 && pending == nil)
      if mode == "cancel" || mode == "routeClosed" {
        precondition(closed && node == nil && engine == nil && timer == nil)
        precondition(observers.isEmpty && routeObserver == nil)
        precondition(ring.isEmpty && size == 0 && scheduled == 0 && scheduledBuffers == 0)
        DispatchQueue.main.async { done() }
        return
      }
      precondition(!running)
      switch mode {
      case "freezeRate", "freezeDevice", "freezeRead", "freezeRateRead":
        let device = FakeProperties()
        device.sampleRate = 48000
        device.channels = [2]
        if mode == "freezeRate" || mode == "freezeRateRead" {
          device.failSelector = kAudioDevicePropertyNominalSampleRate
        }
        routeObserver?.stop()
        try! observeDefaultOutput(device)
        // 撤销已提交的后继时，通知尚未送达。不得拿旧游标到新路由补播。
        if mode == "freezeDevice" { device.device = 20 }
        else if mode == "freezeRead" { device.readFailure = true }
        else if mode == "freezeRateRead" { device.sampleRate = nil }
        else { device.sampleRate = 44100 }
        call("freezePcm", bytes: nil) { result in
          let expected = mode.hasSuffix("Read") ? "nativeFailure" : "routeChanged"
          guard (result as? FlutterError)?.code == expected else {
            print("FAIL", mode, "expected", expected, "received", String(describing: result))
            exit(1)
          }
          precondition(device.removes == 1 && device.formatCallbacks.isEmpty)
          self.inspectRecovery("routeClosed", done)
        }
        return
      case "hold", "route", "silentRate", "queuedRate", "expiredRate", "stableRate":
        precondition(idleUntil != nil && size == 1152 && scheduled == 0)
        if mode.hasSuffix("Rate") {
          let device = FakeProperties()
          device.sampleRate = 48000
          device.channels = [2]
          if mode == "silentRate" { device.failSelector = kAudioDevicePropertyNominalSampleRate }
          routeObserver?.stop()
          try! observeDefaultOutput(device)
          if mode != "silentRate" { precondition(device.formatCallbacks.count == 2) }
          let expired = mode == "expiredRate"
          if expired {
            // 让等待期限到达，保留已暂停节点上的后继，随后才改变设备格式。
            idleUntil = .now()
            pump()
            precondition(idleUntil == nil && node?.isPlaying == false && scheduled == 576)
          }
          if mode != "stableRate" { device.sampleRate = 44100 }
          device.formatReads.removeAll()
          device.duringRead = { [weak self] in
            guard let self = self else { preconditionFailure() }
            if expired {
              precondition(self.idleUntil == nil && self.node?.isPlaying == false)
            } else {
              precondition(self.idleUntil != nil && self.node?.isPlaying == true)
              precondition(self.size == 1152 && self.scheduled == 0)
            }
          }
          call("markPcm", bytes: nil) { error in precondition(error == nil) }
          queue.async { [self] in
            if mode == "stableRate" {
              precondition(device.formatReads == [kAudioDevicePropertyNominalSampleRate,
                                                kAudioDevicePropertyStreamConfiguration])
              device.duringRead = nil
              call("endInput", bytes: nil) { error in precondition(error == nil) }
              return
            }
            guard closed && device.removes == 1 && device.formatCallbacks.isEmpty else {
              print("FAIL", mode, "stale output accepted successor, scheduled", scheduled)
              exit(1)
            }
            inspectRecovery("routeClosed", done)
          }
          return
        }
        if mode == "route" {
          // 在串行队列上确认持有首块后立即注入，避免主队列往返越过等待期限。
          for _ in 0..<2 {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine!)
          }
          inspectRecovery("routeClosed", done)
          return
        }
      case "decoded", "bounded":
        precondition(idleUntil == nil && node?.isPlaying == false && scheduled == 0)
      case "pressure":
        precondition(idleUntil == nil && !paused && scheduled == 1152)
      case "expired":
        precondition(idleUntil == nil && !paused && scheduled == 576)
      default:
        precondition(idleUntil == nil && paused && node?.isPlaying == false)
      }
      DispatchQueue.main.async { done() }
    }
  }
}

@main
struct RecoveryProbe {
  static func run(_ modes: ArraySlice<String>) {
    guard let mode = modes.first else { exit(0) }
    // 实验组靠水位起播，不提前通知任何段末。
    let unmarked = CommandLine.arguments.contains("--recovery-unmarked")
    // 跨块保留半帧，覆盖首块耗尽时输入环仍有残字节的情况。
    let decoded = mode == "decoded" || mode == "bounded"
    let odd = unmarked && mode != "eof" && !decoded
    let config: [String: Any] = [
      "input": ["sampleRate": 48000, "channels": 1], "startPaused": true,
      "boundedDecodedInput": mode == "bounded",
      "buffers": ["inputCapacityBytes": odd ? 1153 : 1152, "decodedCapacityUs": 500000,
        "startupWatermarkUs": unmarked ? 12000 : 60000, "resumeWatermarkUs": 120000, "maxWriteBytes": odd ? 1153 : 1152]]
    var writes = 0
    let invalidated = ["route", "silentRate", "queuedRate", "expiredRate", "freezeRate", "freezeDevice", "freezeRead", "freezeRateRead"].contains(mode)
    var supplied = false
    var failed = false
    var output: PcmOutput!
    func send(_ command: String, _ next: @escaping () -> Void) {
      var bytes: Data?
      if command == "write" {
        let extra = !odd ? 0 : (writes == 0 ? 1 : writes == 1 ? -1 : 0)
        bytes = Data(count: 1152 + extra)
        writes += 1
      }
      let method = mode == "decoded" && command == "write" ? "writeDecoded" : command
      output.call(method, bytes: bytes) { value in
        if command == "freezePcm" { precondition(value as? Int64 == 576) }
        else if let value = value { fatalError("\(command): \(value)") }
        next()
      }
    }
    func finish() {
      send("markPcm") {
        send("resume") { send("endInput") {} }
      }
    }
    output = PcmOutput(generation: 1, config: config) { event in
      let state = event["state"] as? String
      let position = event["positionUs"] as? Int64
      if state == "failed" {
        if mode == "truncated" {
          precondition(supplied && !failed && position == 12000)
          precondition(event["errorCode"] as? String == "truncatedInput")
          failed = true
          output.inspectRecovery("routeClosed") {
            print("recovery truncated rejected partial frame")
            output = nil
            run(modes.dropFirst())
          }
          return
        }
        precondition(invalidated && supplied && !failed && position == 12000)
        let expected = mode.hasSuffix("Read") ? "nativeFailure" : "routeChanged"
        precondition(event["errorCode"] as? String == expected && event["bufferedUs"] as? Int == 0)
        failed = true
      }
      if state == "buffering" && position == 12000 && !supplied {
        supplied = true
        if decoded {
          output.inspectRecovery(mode) { send("endInput") {} }
          return
        }
        if mode == "eof" {
          send("endInput") {}
          return
        }
        if mode == "truncated" {
          output.call("endInput", bytes: nil) { value in
            precondition((value as? FlutterError)?.code == "truncatedInput")
          }
          return
        }
        send("write") {
          output.inspectRecovery(invalidated || mode == "stableRate" ? mode : "hold") {
            if invalidated {
              precondition(failed)
              print("recovery \(mode) failed once at 12000 us and discarded held PCM")
              output = nil
              run(modes.dropFirst())
            } else if mode == "cancel" {
              output.close {
                output.inspectRecovery(mode) {
                  print("recovery cancel released held PCM")
                  output = nil
                  run(modes.dropFirst())
                }
              }
            } else if mode == "expired" {
              DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) {
                output.inspectRecovery(mode, finish)
              }
            } else {
              send(mode == "pressure" ? "write" : mode) { output.inspectRecovery(mode, finish) }
            }
          }
        }
      }
      if state == "completed" {
        let expected: Int64 = mode == "pressure" ? 36000 : (mode == "eof" || decoded ? 12000 : 24000)
        precondition(!invalidated && supplied && position == expected)
        print("recovery \(mode) \(position!) us")
        output = nil
        run(modes.dropFirst())
      }
    }
    output.open { error in
      if let error = error { fatalError("\(error)") }
      send("write") {
        if unmarked { send("resume") {} }
        else { send("markPcm") { send("resume") {} } }
      }
    }
  }

  static func main() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("Recovery timed out") }
    var modes = ["freezeRate", "freezeDevice", "freezeRead", "freezeRateRead", "pause", "freezePcm",
         "pressure", "route", "silentRate", "queuedRate", "expiredRate", "stableRate", "expired", "cancel"]
    if CommandLine.arguments.contains("--recovery-unmarked") {
      modes += ["eof", "truncated", "decoded", "bounded"]
    }
    run(modes[...])
    dispatchMain()
  }
}
