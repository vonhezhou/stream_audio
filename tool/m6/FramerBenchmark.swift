import Foundation

// Compile with -O. Measures framing only, excluding disk I/O and audio rendering.
@main struct FramerBenchmark {
  static func run(_ data: Data, kind: String, chunk: Int, rounds: Int) throws -> (Int, UInt64) {
    var count = 0
    var checksum: UInt64 = 0
    for _ in 0..<rounds {
      let parser = CompressedFramer(kind: kind, capacity: 8192)
      var offset = 0
      while offset < data.count {
        let n = parser.append(data, offset: offset, limit: min(chunk, data.count - offset))
        precondition(n > 0, "Framer stopped accepting input")
        offset += n
        while let packet = try parser.next(eof: false) {
          count += 1
          checksum &+= UInt64(packet.bytes.count)
          checksum &+= UInt64(packet.bytes.first!) + UInt64(packet.bytes.last!)
        }
      }
      while let packet = try parser.next(eof: true) {
        count += 1
        checksum &+= UInt64(packet.bytes.count)
        checksum &+= UInt64(packet.bytes.first!) + UInt64(packet.bytes.last!)
      }
    }
    return (count, checksum)
  }

  static func main() throws {
    let root = CommandLine.arguments[1]
    let rounds = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 1000
    precondition(rounds > 0)
    for name in ["tone", "tone_stereo"] {
      for (kind, ext) in [("mp3", "mp3"), ("adts", "aac")] {
        let data = try Data(contentsOf: URL(fileURLWithPath: "\(root)/example/assets/audio/\(name).\(ext)"))
        for chunk in [1, 17, 511, 8192] {
          _ = try run(data, kind: kind, chunk: chunk, rounds: 20)
          var times: [Double] = []
          var result = (0, UInt64(0))
          for _ in 0..<7 {
            let start = DispatchTime.now().uptimeNanoseconds
            result = try run(data, kind: kind, chunk: chunk, rounds: rounds)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
          }
          times.sort()
          let row: [String: Any] = [
            "fixture": name, "kind": kind, "chunk": chunk, "rounds": rounds,
            "bytes": data.count * rounds, "packets": result.0, "checksum": result.1,
            "medianSeconds": times[3], "maxSeconds": times[6],
            "mibPerSecond": Double(data.count * rounds) / times[3] / 1048576,
          ]
          print(String(data: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), encoding: .utf8)!)
        }
      }
    }
  }
}
