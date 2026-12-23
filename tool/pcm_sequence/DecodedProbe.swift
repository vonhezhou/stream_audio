import Foundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

// 仅测试进程保留参考波形。每段创建独立解析器和解码器，播放端跨段复用。
@main
final class DecodedProbe {
  let limits: [String: Any] = ["inputCapacityBytes": 262144, "decodedCapacityUs": 500000,
    "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000, "maxWriteBytes": 65536,
    "maxPacketsPerWrite": 64]
  let capture = Capture()
  var output: PcmOutput!
  var decoder: CompressedOutput!
  var reference = [Int16]()
  var split = 0
  var offset: Int64 = 0
  var fixtures = [(String, Data)]()
  var count = 2
  var marked = 0
  var busy = false
  var position: Int64 = 0
  var gaps = 0
  var started = false
  var soak: Bool { !fixtures.isEmpty }

  static func main() {
    let probe = DecodedProbe()
    if CommandLine.arguments[1] == "--soak" {
      probe.count = Int(CommandLine.arguments[2])!
      precondition(probe.count >= 3 && probe.count % 3 == 0)
      let json = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
      let files = try! JSONDecoder().decode([String: String].self, from: json)
      for (kind, name) in [("mp3", "MP3"), ("adts", "ADTS"), ("oggOpus", "OGG")] {
        probe.fixtures.append((kind, Data(base64Encoded: files["SILENT_" + name]!)!))
      }
      print("pid", ProcessInfo.processInfo.processIdentifier)
      fflush(stdout)
    }
    probe.start()
    let timeout = 10.0 + (probe.soak ? Double(probe.count) * 0.384 : 0)
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { fatalError("Probe timed out") }
    dispatchMain()
  }
  func start() {
    let rate = soak || CommandLine.arguments[1] == "oggOpus" ? 48000 : 24000
    let config: [String: Any] = ["input": ["sampleRate": rate, "channels": 1], "buffers": limits, "boundedDecodedInput": soak]
    output = PcmOutput(generation: 1, config: config) { [self] event in
      if event["state"] as? String == "failed" { fatalError("\(event)") }
      if soak {
        let next = event["positionUs"] as! Int64
        precondition(next >= position)
        position = next
        let state = event["state"] as! String
        if state == "playing" { started = true }
        if state == "buffering" && started { gaps += 1; started = false }
        if state == "completed" {
          precondition(marked == count && position == Int64(count) * 384000)
          print("completed", marked, position, "gaps", gaps)
          exit(gaps == 0 ? 0 : 1)
        }
        pump()
        return
      }
      if event["state"] as? String == "completed" {
        capture.check(reference, split: split)
        exit(0)
      }
    }
    output.open { [self] error in
      check(error)
      if soak { pump(); return }
      output.probeTap(capture)
      decode(1)
    }
  }
  func check(_ error: Any?) {
    if let error = error { fatalError("\(error)") }
  }
  // 同时最多两个未播放完的请求，标记确认与播放进度都可能先到。
  func pump() {
    guard !busy, marked < count, marked < Int(position / 384000) + 2 else { return }
    busy = true
    decode(marked + 1)
  }

  func input(_ index: Int) -> (String, Data) {
    if soak { return fixtures[(index - 1) % fixtures.count] }
    let kind = CommandLine.arguments[index]
    let file = ["mp3": "tone.mp3", "adts": "tone.aac", "oggOpus": "opus_mono.ogg"][kind]!
    let root = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "example/assets/audio"
    let bytes = try! Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent(file))
    return (kind, bytes)
  }
  func decode(_ index: Int) {
    offset = 0
    let (kind, bytes) = input(index)
    let config: [String: Any] = ["input": ["kind": kind], "buffers": limits, "decodeOnly": true]
    decoder = CompressedOutput(generation: Int64(index), config: config) { [self] event in
      if event["state"] as? String == "failed" { fatalError("\(event)") }
      if let length = event["length"] as? Int {
        let data = decoder.readDecoded(offset, length)!
        offset += Int64(length)
        if !soak { data.withUnsafeBytes { reference.append(contentsOf: $0.bindMemory(to: Int16.self)) } }
        output.call("writeDecoded", bytes: data) { [self] error in
          check(error)
          decoder.call("acceptDecoded", bytes: nil, result: check)
        }
      } else if event["state"] as? String == "completed" {
        output.call("markPcm", bytes: nil) { [self] error in
          check(error)
          if soak {
            precondition(offset == 18432 * 2 && index == marked + 1)
            marked = index
            busy = false
            if marked < count { pump(); return }
            output.call("endInput", bytes: nil, result: check)
          } else if index == 1 {
            split = reference.count
            decode(2)
          } else {
            output.call("endInput", bytes: nil, result: check)
          }
        }
      }
    }
    decoder.open { [self] error in
      check(error)
      decoder.call("write", bytes: bytes) { [self] error in
        check(error)
        decoder.call("endInput", bytes: nil, result: check)
      }
    }
  }
}
