// 与 PcmOutput.swift 合并编译。只停底层节点，模拟已起播的设备不再归还容量。
extension PcmOutput {
  func stallNode() {
    queue.async { [self] in
      precondition(running && !paused && !ended && boundaries.isEmpty)
      precondition(pending != nil && scheduled > 0)
      node!.pause()
    }
  }

  func checkReleased() {
    queue.async { [self] in
      precondition(closed && pending == nil && node == nil && engine == nil && timer == nil)
      precondition(scheduled == 0 && ring.isEmpty)
      print("PASS unsealed write released after outputStalled")
      exit(0)
    }
  }
}

@main
struct StalledWriteProbe {
  static func main() {
    let config: [String: Any] = [
      "input": ["sampleRate": 48000, "channels": 1],
      "buffers": ["inputCapacityBytes": 11520, "decodedCapacityUs": 120000,
                  "startupWatermarkUs": 60000, "resumeWatermarkUs": 60000, "maxWriteBytes": 11520]]
    var failed = false
    var start: Int64 = 0
    let output = PcmOutput(generation: 1, config: config) { event in
      let state = event["state"] as? String
      precondition(state != "completed")
      if state == "failed" {
        let elapsed = Int64(ProcessInfo.processInfo.systemUptime * 1000) - start
        precondition(!failed && elapsed >= 10000)
        precondition(event["errorCode"] as? String == "outputStalled" && event["bufferedUs"] as? Int == 0)
        print("outputStalled after", elapsed, "ms")
        failed = true
      }
    }
    output.open { error in
      precondition(error == nil)
      start = Int64(ProcessInfo.processInfo.systemUptime * 1000)
      output.call("writeDecoded", bytes: Data(count: 48000)) { result in
        precondition(failed && (result as? FlutterError)?.code == "cancelled")
        output.checkReleased()
      }
      output.stallNode()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { fatalError("Pending PCM was not released") }
    dispatchMain()
  }
}
