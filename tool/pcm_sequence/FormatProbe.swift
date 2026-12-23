import Foundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

// 每个进程只解码一个逻辑请求。保留失败前已交付的 PCM，终态后等待关闭回执。
@main
final class FormatProbe {
  var decoder: CompressedOutput!
  var pcm = Data()
  var offset = 0
  var rate = 0
  var channels = 0
  var terminal = false

  static func main() {
    let args = CommandLine.arguments
    let probe = FormatProbe()
    let input = try! Data(contentsOf: URL(fileURLWithPath: args[2]))
    let chunk = Int(args[3])!
    precondition((1...8192).contains(chunk))
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fatalError("Decode timed out") }
    probe.run(args[1], input, chunk, URL(fileURLWithPath: args[4]))
    dispatchMain()
  }

  func run(_ kind: String, _ input: Data, _ chunk: Int, _ output: URL) {
    let limits = ["inputCapacityBytes": 8192, "maxWriteBytes": 8192,
                  "decodedCapacityUs": 500000, "maxPacketsPerWrite": 64]
    let config: [String: Any] = ["input": ["kind": kind], "buffers": limits, "decodeOnly": true]
    func check(_ result: Any?) {
      if let result = result {
        guard terminal, let error = result as? FlutterError,
              ["inputClosed", "cancelled"].contains(error.code) else { fatalError("\(result)") }
      }
    }
    func send(_ result: Any?) {
      check(result)
      if terminal { return }
      if offset == input.count {
        decoder.call("endInput", bytes: nil, result: check)
        return
      }
      let end = min(input.count, offset + chunk)
      let block = input.subdata(in: offset..<end)
      offset = end
      decoder.call("write", bytes: block, result: send)
    }
    decoder = CompressedOutput(generation: 1, config: config) { [self] event in
      precondition(!terminal)
      if let length = event["length"] as? Int {
        let r = event["rate"] as! Int, c = event["channels"] as! Int
        precondition((rate == 0 || (rate == r && channels == c)) && length % (2*c) == 0)
        rate = r; channels = c
        pcm.append(decoder.readDecoded(Int64(pcm.count), length)!)
        decoder.call("acceptDecoded", bytes: nil, result: check)
      } else if let state = event["state"] as? String, state == "completed" || state == "failed" {
        terminal = true
        precondition(state != "completed" || offset == input.count)
        decoder.close { [self] in
          try! pcm.write(to: output)
          let row: [String: Any] = ["state": state, "code": event["errorCode"] as? String ?? "",
            "rate": rate, "channels": channels, "frames": pcm.count / (2 * max(1, channels))]
          print(String(data: try! JSONSerialization.data(withJSONObject: row), encoding: .utf8)!)
          exit(0)
        }
      }
    }
    decoder.open(send)
  }
}
