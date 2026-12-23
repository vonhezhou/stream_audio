// 只拼接到测试进程，以真实的 engine 实例限定通知范围。
extension PcmOutput {
  func injectOpeningEvent(_ engine: AVAudioEngine, connected: Bool) throws {
    guard connected == CommandLine.arguments.contains("--connected") else { return }
    #if os(iOS)
    injectOpeningSessionEvent()
    #endif
    if generation == 10 {
      // 通知已入队，当前 open 尚未退出。分别在启动前和启动返回后走同一 catch。
      NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
      #if os(iOS)
      NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
      #endif
      throw NSError(domain: "EngineProbe.OpenFailure", code: 10)
    }
    if generation == 4 {
      NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
      queue.async { [self] in
        precondition(closed && observers.isEmpty && self.engine == nil, "Missed opening engine notification")
      }
    }
  }

  #if os(iOS)
  func checkSessionShutdown() {
    queue.async { [self] in
      precondition(closed && observers.isEmpty, "Missed opening session notification")
    }
  }

  func injectOpeningSessionEvent() {
    let center = NotificationCenter.default
    func interrupt(_ type: AVAudioSession.InterruptionType) {
      center.post(name: AVAudioSession.interruptionNotification, object: nil,
                  userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }
    switch generation {
    case 5: center.post(name: AVAudioSession.routeChangeNotification, object: nil)
    case 6: interrupt(.began)
    case 7: center.post(name: AVAudioSession.mediaServicesWereLostNotification, object: nil)
    case 8: center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    case 9: interrupt(.ended)
    default: return
    }
  }
  #endif

  func checkReleased(_ done: @escaping () -> Void) {
    // 等排在异常之前的通知处理完，再在主队列检查是否多发了事件。
    queue.async { [self] in
      precondition(closed && observers.isEmpty && timer == nil && engine == nil && node == nil)
      precondition(pending == nil && ring.isEmpty)
      #if os(macOS)
      precondition(routeObserver == nil)
      #endif
      DispatchQueue.main.async { done() }
    }
  }

  #if os(macOS)
  func changeFormatSilently(_ ready: @escaping () -> Void) {
    queue.async { [self] in
      precondition(paused && pending != nil && rendered == 0)
      let device = FakeProperties()
      device.channels = [2]
      device.sampleRate = 48000
      let subscribed = CommandLine.arguments.contains("--connected")
      if !subscribed { device.failSelector = kAudioDevicePropertyStreamConfiguration }
      routeObserver?.stop()
      try! observeDefaultOutput(device)
      // 订阅成功时保留通知，验证命令先入队的恢复窗口。
      if subscribed { precondition(device.formatCallbacks.count == 2) }
      device.channels = [1, 1]
      DispatchQueue.main.async { ready() }
    }
  }

  func installRateObserver(_ device: FakeProperties, short: Bool = false) {
    queue.async { [self] in
      precondition(paused && rendered == 0 && (short ? !started && (ended || boundaries.count == 2) : pending != nil))
      // 第二轮模拟驱动在引擎准备好后才允许读取格式，始终拒绝订阅。
      let delayed = CommandLine.arguments.contains("--connected")
      device.channels = [2]
      if !delayed { device.sampleRate = 48000 }
      device.failSelector = kAudioDevicePropertyNominalSampleRate
      routeObserver?.stop()
      try! observeDefaultOutput(device)
      if delayed { device.sampleRate = 48000 }
    }
  }

  func changeShortRate(_ device: FakeProperties, change: Bool) {
    queue.async { [self] in
      precondition(running && (drain == .pending || boundaries.count == 2))
      device.formatReads.removeAll()
      if change { device.sampleRate = 44100 }
    }
  }

  func changePlayingRate(_ device: FakeProperties) {
    queue.async { [self] in
      precondition(running && rendered > 0 && pending != nil)
      device.sampleRate = 44100
      device.formatReads.removeAll()
    }
  }

  func checkRejectedResume(_ done: @escaping () -> Void) {
    queue.async { [self] in
      guard closed && !started && rendered == 0 && pending == nil && routeObserver == nil else {
        print("FAIL: resumed stale format without a CoreAudio notification")
        exit(1)
      }
      DispatchQueue.main.async { done() }
    }
  }
  #endif

  func invalidateBlockedEngine(_ done: @escaping (AVAudioEngine) -> Void) {
    queue.async { [self] in
      precondition(paused && pending != nil && rendered == 0)
      let original = engine!
      for _ in 0..<2 {
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: original)
      }
      queue.async { [self] in
        precondition(closed && !original.isRunning && engine == nil && node == nil)
        precondition(pending == nil && observers.isEmpty && ring.isEmpty)
        DispatchQueue.main.async { done(original) }
      }
    }
  }
}

@main
final class EngineProbe {
  var outputs = [Int: PcmOutput]()
  var terminals = Set<Int>()
  var cancelled = 0
  var failureReplies = 0

  static func main() {
    let probe = EngineProbe()
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("Engine isolation timed out") }
    probe.open(1) {
      probe.open(2) {
        let old = probe.outputs[1]!
        old.call("writeDecoded", bytes: Data(count: 4800)) { result in
          precondition((result as? FlutterError)?.code == "cancelled")
          probe.cancelled += 1
        }
        old.invalidateBlockedEngine { engine in
          precondition(probe.cancelled == 1 && probe.terminals == [1])
          probe.open(3) {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
            probe.open(4) {
              probe.play(2)
              probe.play(3)
            }
          }
        }
      }
    }
    dispatchMain()
  }

  func config(stereo: Bool) -> [String: Any] {
    [
      "input": ["sampleRate": stereo ? 48000 : 24000, "channels": stereo ? 2 : 1],
      "startPaused": true, "boundedDecodedInput": true,
      "buffers": ["inputCapacityBytes": 65536, "decodedCapacityUs": 50000,
                  "startupWatermarkUs": 10000, "resumeWatermarkUs": 20000, "maxWriteBytes": 65536]]
  }

  #if os(macOS)
  func checkPlayingChange() {
    var input = config(stereo: false)
    input["buffers"] = ["inputCapacityBytes": 144000, "decodedCapacityUs": 500000,
                        "startupWatermarkUs": 10000, "resumeWatermarkUs": 20000, "maxWriteBytes": 144000]
    let device = FakeProperties()
    var injected = false
    let output = PcmOutput(generation: 13, config: input) { [self] event in
      let position = event["positionUs"] as! Int64
      let state = event["state"] as! String
      if state == "playing" && position > 0 && !injected {
        injected = true
        outputs[13]!.changePlayingRate(device)
      }
      if state == "failed" {
        precondition(injected && terminals.insert(13).inserted)
        precondition(event["errorCode"] as? String == "routeChanged")
        precondition(event["bufferedUs"] as? Int == 0)
        print("PASS silent rate change during continuous playback at", position, "us")
      }
    }
    outputs[13] = output
    output.open { [self] error in
      precondition(error == nil)
      output.call("write", bytes: Data(count: 144000)) { [self] result in
        guard (result as? FlutterError)?.code == "cancelled" && terminals.contains(13) else {
          print("FAIL: stale rate remained active through the entire blocked write")
          exit(1)
        }
        output.checkReleased { [self] in
          precondition(device.formatReads == [kAudioDevicePropertyNominalSampleRate])
          checkDrainChange(true)
        }
      }
      output.installRateObserver(device)
      output.call("resume", bytes: nil) { error in precondition(error == nil) }
    }
  }

  func checkDrainChange(_ change: Bool) {
    let id = change ? 14 : 15
    let device = FakeProperties()
    let output = PcmOutput(generation: Int64(id), config: config(stereo: false)) { [self] event in
      guard let state = event["state"] as? String, state == "failed" || state == "completed" else { return }
      precondition(terminals.insert(id).inserted)
      guard change ? event["errorCode"] as? String == "routeChanged" : state == "completed" else {
        print("FAIL drain change=\(change), state=\(state), reads=\(device.formatReads)")
        exit(1)
      }
      precondition(event["positionUs"] as? Int64 == 50000)
      outputs[id]!.checkReleased { [self] in
        let expected = change ? [kAudioDevicePropertyNominalSampleRate] :
          [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyStreamConfiguration]
        precondition(device.formatReads == expected)
        print("PASS drain change=\(change), state=\(state)")
        if change { checkDrainChange(false) } else { checkBoundaryChange(true) }
      }
    }
    outputs[id] = output
    output.open { error in
      precondition(error == nil)
      output.call("writeDecoded", bytes: Data(count: 2400)) { error in
        precondition(error == nil)
        output.call("endInput", bytes: nil) { error in
          precondition(error == nil)
          output.installRateObserver(device, short: true)
          output.call("resume", bytes: nil) { error in precondition(error == nil) }
          output.changeShortRate(device, change: change)
        }
      }
    }
  }

  func checkBoundaryChange(_ change: Bool) {
    let id = change ? 16 : 17
    let device = FakeProperties()
    var positions = [Int64]()
    let output = PcmOutput(generation: Int64(id), config: config(stereo: false)) { [self] event in
      let state = event["state"] as! String
      let position = event["positionUs"] as! Int64
      if state == "failed" || state == "completed" {
        precondition(terminals.insert(id).inserted)
        precondition(change ? event["errorCode"] as? String == "routeChanged" : state == "completed")
        precondition(position == (change ? 25000 : 50000))
        precondition(positions == (change ? [] : [25000, 50000]))
        outputs[id]!.checkReleased { [self] in
          print("PASS boundary change=\(change) state=\(state) positions=\(positions)")
          if change { checkBoundaryChange(false) } else { checkOpeningFailure() }
        }
      } else if position > 0 && position != positions.last {
        if change {
          print("FAIL stale boundary at \(position) us, state=\(state)")
          exit(1)
        }
        positions.append(position)
        if position == 50000 {
          outputs[id]!.call("endInput", bytes: nil) { error in precondition(error == nil) }
        }
      }
    }
    outputs[id] = output
    func enqueue(_ remaining: Int) {
      output.call("writeDecoded", bytes: Data(count: 1200)) { error in
        precondition(error == nil)
        output.call("markPcm", bytes: nil) { error in
          precondition(error == nil)
          if remaining > 1 { enqueue(remaining - 1); return }
          output.installRateObserver(device, short: true)
          output.call("resume", bytes: nil) { error in precondition(error == nil) }
          output.changeShortRate(device, change: change)
        }
      }
    }
    output.open { error in precondition(error == nil); enqueue(2) }
  }

  func checkSilentChange() {
    let output = PcmOutput(generation: 12, config: config(stereo: false)) { [self] event in
      guard event["state"] as? String == "failed" else { return }
      precondition(terminals.insert(12).inserted)
      precondition(event["errorCode"] as? String == "routeChanged")
      precondition(event["bufferedUs"] as? Int == 0)
    }
    outputs[12] = output
    output.open { [self] error in
      precondition(error == nil)
      output.call("writeDecoded", bytes: Data(count: 4800)) { [self] result in
        if (result as? FlutterError)?.code == "cancelled" { cancelled += 1 }
      }
      output.changeFormatSilently {
        output.call("resume", bytes: nil) { [self] result in
          precondition((result as? FlutterError)?.code == "routeChanged")
          output.checkRejectedResume { [self] in
            precondition(terminals.contains(12) && cancelled == 2)
            print("PASS silent channel change blocked before play and cancelled pending write")
            checkPlayingChange()
          }
        }
      }
    }
  }
  #endif

  func checkOpeningFailure() {
    let failed = PcmOutput(generation: 10, config: config(stereo: false)) { _ in
      fatalError("Failed open must not also emit a snapshot")
    }
    outputs[10] = failed
    failed.open { [self] result in
      failureReplies += 1
      let error = result as? FlutterError
      precondition(failureReplies == 1 && error?.code == "nativeFailure")
      precondition(error?.message?.contains("EngineProbe.OpenFailure") == true)
      failed.checkReleased { [self] in
        open(11) { [self] in play(11) }
      }
    }
  }

  func open(_ id: Int, ready: @escaping () -> Void) {
    let output = PcmOutput(generation: Int64(id), config: config(stereo: id == 3 || id == 11)) { [self] event in
      let state = event["state"] as! String
      guard state == "failed" || state == "completed" else { return }
      precondition(terminals.insert(id).inserted)
      if id == 1 || id == 4 || (5...8).contains(id) {
        let expected = id == 6 ? "audioInterrupted" : (id >= 7 ? "mediaServicesReset" : "routeChanged")
        precondition(state == "failed" && event["errorCode"] as? String == expected)
        precondition(event["bufferedUs"] as? Int == 0)
      } else {
        precondition(state == "completed" && event["positionUs"] as? Int64 == 50000)
      }
      if id == 11 {
        precondition(failureReplies == 1)
        print("PASS queued notification and open error: one nativeFailure, no snapshot, stereo replacement completed 50000 us")
        exit(0)
      }
      if terminals.count == 4 {
        precondition(cancelled == 1)
        print("PASS startup and scoped engine notifications, blocked write cancelled once, peer and replacement completed 50000 us")
        #if os(iOS)
        openSessionProbe(5)
        #else
        checkSilentChange()
        #endif
      }
      #if os(iOS)
      if (5...8).contains(id) { openSessionProbe(id + 1) }
      if id == 9 {
        precondition(terminals.count == 9)
        print("PASS startup route, interruption, media loss/reset and recovery after interruption ended")
        checkOpeningFailure()
      }
      #endif
    }
    outputs[id] = output
    output.open { error in precondition(error == nil); ready() }
  }

  #if os(iOS)
  func openSessionProbe(_ id: Int) {
    open(id) { [self] in
      if id == 9 { play(id); return }
      outputs[id]!.checkSessionShutdown()
    }
  }
  #endif

  func play(_ id: Int) {
    let output = outputs[id]!
    output.call("writeDecoded", bytes: Data(count: id == 3 || id == 11 ? 9600 : 2400)) { error in
      precondition(error == nil)
      output.call("endInput", bytes: nil) { error in
        precondition(error == nil)
        output.call("resume", bytes: nil) { error in precondition(error == nil) }
      }
    }
  }
}
