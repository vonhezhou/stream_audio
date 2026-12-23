import Foundation

// 直接驱动原生恢复窗口。Dart 的代次选择、撤销时机另由 decoded_sequence_test 验证。
@main
final class ReplayWindowProbe {
  let limits = ["inputCapacityBytes": 262144, "decodedCapacityUs": 2500000,
                "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000,
                "maxWriteBytes": 65536, "maxPacketsPerWrite": 64]
  let capture = Capture()
  var decoder: CompressedOutput!
  var output: PcmOutput!
  var original = Data()
  let retained = 82560 * 2
  var start: Int { original.count - retained }

  static func main() {
    let file = URL(fileURLWithPath: CommandLine.arguments[1])
    let probe = ReplayWindowProbe()
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("Replay timed out") }
    probe.decode(try! Data(contentsOf: file), wrapped: file.lastPathComponent == "opus_speech_8s.ogg")
    dispatchMain()
  }

  func check(_ value: Any?) {
    if let value = value { fatalError("\(value)") }
  }

  func decode(_ bytes: Data, wrapped: Bool) {
    let config: [String: Any] = ["input": ["kind": "oggOpus"], "buffers": limits, "decodeOnly": true]
    decoder = CompressedOutput(generation: 1, config: config) { [self] event in
      if event["state"] as? String == "failed" { fatalError("\(event)") }
      if let count = event["length"] as? Int {
        precondition(event["rate"] as? Int == 48000 && event["channels"] as? Int == 1)
        original.append(decoder.readDecoded(Int64(original.count), count)!)
        decoder.call("acceptDecoded", bytes: nil, result: check)
      } else if event["state"] as? String == "completed" {
        precondition(original.count == (wrapped ? 768000 : retained))
        if wrapped {
          // 2.5 秒内容加一个在途块。首个恢复块在第 8192 字节跨环尾。
          let capacity = 240000 + 65536
          precondition(capacity - start % capacity == 8192)
          let oldest = original.count - capacity
          precondition(decoder.readDecoded(Int64(oldest - 2), 2) == nil)
          precondition(decoder.readDecoded(Int64(oldest), 2) == original.subdata(in: oldest..<(oldest + 2)))
        }
        open(1)
      }
    }
    decoder.open { [self] result in
      check(result)
      decoder.call("write", bytes: bytes) { [self] result in
        check(result)
        decoder.call("endInput", bytes: nil, result: check)
      }
    }
  }

  func open(_ generation: Int64) {
    let config: [String: Any] = ["input": ["sampleRate": 48000, "channels": 1],
      "buffers": limits, "startPaused": true, "boundedDecodedInput": true]
    output = PcmOutput(generation: generation, config: config) { [self] event in
      if event["state"] as? String == "failed" { fatalError("\(event)") }
      if event["state"] as? String == "completed" {
        precondition(generation == 3)
        let frames = retained / 2 + 2 + 9600
        precondition(event["positionUs"] as? Int64 == Int64(frames) * 1000000 / 48000)
        let samples = original.withUnsafeBytes { Array($0.bindMemory(to: Int16.self).suffix(retained / 2)) }
        capture.check([113] + samples + [-113], split: 1 + 32768, entire: true, silentTail: 480)
        print("PASS replay offset=\(start) bytes=\(retained) generations=3")
        exit(0)
      }
    }
    output.open { [self] result in
      check(result)
      output.probeTap(capture)
      // 前后非零标记固定对齐位置，即使原文件以静音开头或结尾也能检查帧数。
      send("write", Data([113, 0])) { self.submit(generation, self.start) }
    }
  }

  func send(_ method: String, _ data: Data? = nil, then: @escaping () -> Void) {
    output.call(method, bytes: data) { [self] result in check(result); then() }
  }

  func submit(_ generation: Int64, _ offset: Int) {
    if offset < original.count {
      let length = min(65536, original.count - offset)
      let block = decoder.readDecoded(Int64(offset), length)!
      precondition(block == original.subdata(in: offset..<(offset + length)))
      send("writeDecoded", block) { self.submit(generation, offset + length) }
      return
    }
    send("markPcm") { [self] in
      if generation < 3 {
        // 后继使用与参考信号不同的非零标记，两代均在暂停期间撤销。
        send("write", Data(repeating: UInt8(generation), count: 960)) { [self] in
          send("markPcm") { [self] in
            output.call("freezePcm", bytes: nil) { [self] cursor in
              precondition(cursor as? Int64 == 0)
              output.close { self.open(generation + 1) }
            }
          }
        }
      } else {
        // 测试专用尾垫使最后一块 tap 数据在节点释放前送达。
        let endMarker = Int16(-113).littleEndian
        let trailer = withUnsafeBytes(of: endMarker) { Data($0) } + Data(count: 19200)
        send("write", trailer) { [self] in
          send("endInput") { self.output.call("resume", bytes: nil, result: self.check) }
        }
      }
    }
  }
}
