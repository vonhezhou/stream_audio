import Foundation
import AVFoundation
import FlutterMacOS

@main struct DarwinLifecycleCheck {
  static func wait(_ label: String, seconds: TimeInterval = 5, until condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(condition(), "Timed out: \(label)")
  }
  static func main() {
    let config: [String: Any] = ["input": ["kind": "pcm", "sampleRate": 24000, "channels": 1, "sampleFormat": "s16le", "layout": "interleaved"],
      "startPaused": true, "audioSessionPolicy": "external", "buffers": ["maxWriteBytes": 65536, "inputCapacityBytes": 65536,
        "decodedCapacityUs": 500000, "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000]]
    for iteration in 0..<10 {
      var events: [[String: Any]] = []
      var output: PcmOutput? = PcmOutput(generation: Int64(iteration + 1), config: config) { events.append($0) }
      weak var released = output
      var opened = false
      output!.open { value in precondition(!(value is FlutterError)); opened = true }
      wait("open") { opened }
      // Test-only inspection gets the actual engine for a correctly scoped notification.
      let engine = Mirror(reflecting: output!).children.first { $0.label == "engine" }!.value as! AVAudioEngine
      var accepted = false
      output!.call("write", bytes: Data(repeating: 0, count: 65536)) { value in precondition(!(value is FlutterError)); accepted = true }
      wait("first write") { accepted }
      var cancelled = false
      output!.call("write", bytes: Data(repeating: 0, count: 65536)) { value in
        precondition((value as? FlutterError)?.code == "cancelled"); cancelled = true
      }
      RunLoop.main.run(until: Date().addingTimeInterval(0.05))
      precondition(!cancelled)
      // Another engine's notification must not affect this stream.
      NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: AVAudioEngine())
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
      precondition(!events.contains { $0["state"] as? String == "failed" })
      NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
      wait("failure and blocked-write cancellation") { cancelled && events.contains { $0["errorCode"] as? String == "routeChanged" } }
      var closed = false
      output!.close { closed = true }
      wait("close") { closed }
      let count = events.count
      NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
      output = nil
      wait("release") { released == nil }
      RunLoop.main.run(until: Date().addingTimeInterval(0.03))
      precondition(events.count == count, "Event after cleanup")
      precondition(events.filter { $0["state"] as? String == "failed" }.count == 1)
      print("Darwin route notification iteration=\(iteration): single failure, cancelled writer, released output")
    }
  }
}
