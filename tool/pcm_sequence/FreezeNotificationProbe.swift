// 与 PcmOutput.swift 拼接编译。仅在探针中控制通知、冻结和播放回调的队列顺序。
enum Change: String, CaseIterable {
  case engine
  #if os(iOS)
  case route, interruption, lost, reset, ended
  #endif

  var error: String? {
    switch self {
    case .engine: return "routeChanged"
    #if os(iOS)
    case .route: return "routeChanged"
    case .interruption: return "audioInterrupted"
    case .lost, .reset: return "mediaServicesReset"
    case .ended: return nil
    #endif
    }
  }

  func post(_ engine: AVAudioEngine) {
    let center = NotificationCenter.default
    switch self {
    case .engine: center.post(name: .AVAudioEngineConfigurationChange, object: engine)
    #if os(iOS)
    case .route: center.post(name: AVAudioSession.routeChangeNotification, object: nil)
    case .lost: center.post(name: AVAudioSession.mediaServicesWereLostNotification, object: nil)
    case .reset: center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    case .interruption, .ended:
      let type: AVAudioSession.InterruptionType = self == .ended ? .ended : .began
      center.post(name: AVAudioSession.interruptionNotification, object: nil,
                  userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    #endif
    }
    if error != nil {
      // 先到的原因优先，重复通知不能多报一次失败。
      center.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }
  }
}

extension PcmOutput {
  func inject(_ change: Change, late: Bool, result: @escaping FlutterResult) {
    let gate = DispatchSemaphore(value: 0)
    if !late {
      queue.async { [self] in
        gate.wait()
        change.post(engine!)
      }
    }
    call("freezePcm", bytes: nil, result: result)
    if late {
      // 主线程尚未交付游标，控制队列已经完成取样。
      queue.sync { change.post(engine!) }
    } else {
      gate.signal()
    }
  }

  func finishWithNotification(_ change: Change?, done: @escaping () -> Void) {
    queue.async { [self] in
      precondition(paused && scheduled + Int(rendered) == 480)
      // 在内容和 EOF 尾帧后追加静音哨兵。控制队列等待哨兵，确保前面的真实回调已排队。
      let sentinel = AVAudioPCMBuffer(pcmFormat: format!, frameCapacity: 1)!
      sentinel.frameLength = 1
      sentinel.floatChannelData![0][0] = 0
      let played = DispatchSemaphore(value: 0)
      node!.scheduleBuffer(sentinel, completionCallbackType: .dataPlayedBack) { _ in played.signal() }
      paused = false
      pump()
      precondition(played.wait(timeout: .now() + 2) == .success)
      change?.post(engine!)
      queue.async { DispatchQueue.main.async { done() } }
    }
  }

  func verifyClosed(_ next: @escaping () -> Void) {
    queue.async { [self] in
      precondition(closed && observers.isEmpty && engine == nil && node == nil)
      precondition(pending == nil && ring.isEmpty && timer == nil)
      DispatchQueue.main.async { next() }
    }
  }
}

@main
final class FreezeNotificationProbe {
  var output: PcmOutput?
  var index = 0
  var failures = [String]()
  var cancelled = 0
  var replies = 0

  static func main() {
    let probe = FreezeNotificationProbe()
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("Freeze notification timed out") }
    probe.run()
    dispatchMain()
  }

  let config: [String: Any] = [
    "input": ["sampleRate": 24000, "channels": 1],
    "startPaused": true, "boundedDecodedInput": true,
    "buffers": ["inputCapacityBytes": 65536, "decodedCapacityUs": 50000,
                "startupWatermarkUs": 10000, "resumeWatermarkUs": 20000, "maxWriteBytes": 65536]]

  var positions = [Int64]()
  var completed = 0
  var failedChecks = 0

  func checkProgress(_ step: Int) {
    let changes: [Change?] = [nil] + Change.allCases
    let methods = ["endInput", "markPcm", "lateEOF"]
    guard step < changes.count * methods.count else { exit(failedChecks == 0 ? 0 : 1) }
    let change = changes[step / methods.count]
    let method = methods[step % methods.count]
    positions.removeAll()
    failures.removeAll()
    completed = 0
    let current = PcmOutput(generation: Int64(index + step + 1), config: config) { [self] event in
      positions.append(event["positionUs"] as! Int64)
      if event["state"] as? String == "completed" { completed += 1 }
      if event["state"] as? String == "failed" {
        precondition(event["bufferedUs"] as? Int == 0)
        failures.append(event["errorCode"] as! String)
      }
    }
    output = current
    current.open { [self] error in
      precondition(error == nil)
      current.call("write", bytes: Data(count: 960)) { precondition($0 == nil) }
      let verify = { [self] in
        let expected = change?.error.map { [$0] } ?? []
        let position: Int64 = expected.isEmpty || method == "lateEOF" ? 20000 : 0
        let ends = expected.isEmpty && method != "markPcm" ? 1 : 0
        let label = "\(method) \(change?.rawValue ?? "stable")"
        if failures == expected && completed == ends && positions.max() == position {
          print("PASS \(label)")
        } else {
          print("FAIL \(label) errors=\(failures) completed=\(completed) positions=\(positions)")
          failedChecks += 1
        }
        current.close {
          current.verifyClosed { [self] in checkProgress(step + 1) }
        }
      }
      if method == "lateEOF" {
        // 内容回调已交付，只剩 EOF 尾帧，失效不得抹掉已确认的进度。
        current.finishWithNotification(nil) {
          current.call("pause", bytes: nil) { precondition($0 == nil) }
          current.call("endInput", bytes: nil) { precondition($0 == nil) }
          current.finishWithNotification(change, done: verify)
        }
      } else {
        current.call(method, bytes: nil) { precondition($0 == nil) }
        current.finishWithNotification(change, done: verify)
      }
    }
  }

  func run() {
    guard index < Change.allCases.count * 2 else { checkProgress(0); return }
    let change = Change.allCases[index / 2], late = index % 2 == 1
    index += 1
    let current = PcmOutput(generation: Int64(index), config: config) { [self] event in
      if event["state"] as? String == "failed" {
        precondition(event["bufferedUs"] as? Int == 0)
        failures.append(event["errorCode"] as! String)
      }
    }
    output = current
    current.open { [self] error in
      precondition(error == nil)
      current.call("writeDecoded", bytes: Data(count: 4800)) { [self] reply in
        precondition((reply as? FlutterError)?.code == "cancelled")
        cancelled += 1
      }
      current.inject(change, late: late) { [self] value in
        replies += 1
        let code = (value as? FlutterError)?.code
        guard code == change.error, code != nil || value as? Int64 == 0 else {
          print("FAIL \(change) late=\(late) expected=\(String(describing: change.error)) got=\(String(describing: value))")
          exit(1)
        }
        let expected = change.error.map { [$0] } ?? []
        precondition(failures == expected)
        current.close { [self] in
          current.verifyClosed { [self] in
            precondition(replies == index && cancelled == index && failures == expected)
            print("PASS \(change) late=\(late)")
            failures.removeAll()
            run()
          }
        }
      }
    }
  }
}
