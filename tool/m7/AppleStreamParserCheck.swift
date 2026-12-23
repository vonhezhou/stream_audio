import Foundation

@main
struct AppleStreamParserCheck {
  static func parse(_ bytes: Data, kind: String, chunk: Int, capacity: Int = 8192) throws -> (Int, UInt64, EncodedFormat?) {
    let parser = AppleStreamParser(kind: kind, capacity: capacity)
    var offset = 0, packets = 0
    var hash: UInt64 = 14695981039346656037
    func drain(_ eof: Bool) throws {
      while let packet = try parser.next(eof: eof) {
        packets += 1
        for byte in packet.bytes { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
      }
    }
    while offset < bytes.count {
      let count = min(chunk, bytes.count - offset)
      var block = bytes.subdata(in: offset..<offset + count)
      var used = 0
      while used < block.count {
        let accepted = parser.append(block, offset: used)
        // Mutating the caller's consumed bytes cannot affect parser ownership.
        block.replaceSubrange(used..<used + accepted, with: repeatElement(UInt8(0x55), count: accepted))
        used += accepted
        try drain(false)
      }
      offset += count
    }
    // Empty pulls during temporary starvation do not finalize the parser.
    for _ in 0..<3 { try drain(false) }
    try drain(true)
    let format = parser.format
    parser.clear(); parser.clear()
    return (packets, hash, format)
  }

  static func main() throws {
    let root = CommandLine.arguments[1]
    var rows: [[String: Any]] = []
    for name in ["tone.mp3", "tone_stereo.mp3", "tone.aac", "tone_stereo.aac"] {
      let kind = name.hasSuffix("mp3") ? "mp3" : "adts"
      let data = try Data(contentsOf: URL(fileURLWithPath: "\(root)/example/assets/audio/\(name)"))
      let baseline = try parse(data, kind: kind, chunk: data.count)
      precondition(baseline.0 == (name == "tone.mp3" ? 15 : name == "tone_stereo.mp3" ? 14 : name == "tone.aac" ? 9 : 16))
      let otherName = name.contains("stereo") ? name.replacingOccurrences(of: "_stereo", with: "") : name.replacingOccurrences(of: "tone", with: "tone_stereo")
      let other = try Data(contentsOf: URL(fileURLWithPath: "\(root)/example/assets/audio/\(otherName)"))
      for variant in ["complete", "truncated", "tailJunk", "formatChange"] {
        let input: Data
        switch variant {
        case "truncated": input = Data(data.dropLast())
        case "tailJunk": input = data + Data(repeating: 0, count: 128)
        case "formatChange": input = data + other
        default: input = data
        }
        let reference = try parse(input, kind: kind, chunk: input.count)
        for capacity in [127, 8192] {
          for chunk in [1, 2, 7, 17, 31, 32, 33, 63, 64, 65, 511, 512, 513, 8192] {
            let result = try parse(input, kind: kind, chunk: chunk, capacity: capacity)
            precondition(result.0 == reference.0 && result.1 == reference.1 && result.2 == reference.2, "\(name) \(variant) \(chunk)")
            rows.append(["fixture": name, "variant": variant, "chunk": chunk, "capacity": capacity, "packets": result.0,
                         "packetHash": String(result.1), "rate": result.2!.rate, "channels": result.2!.channels])
          }
        }
      }
      let empty = try parse(Data(), kind: kind, chunk: 1)
      precondition(empty.0 == 0)
      do { _ = try parse(Data(repeating: 0, count: 12), kind: kind, chunk: 1); fatalError("Junk accepted") }
      catch let error as StreamFailure { precondition(error.code == "malformedInput") }
    }
    // Xing 首帧的处理必须独立于调用者切块，不能只验证不带 Xing 的短音频。
    let xing = try Data(contentsOf: URL(fileURLWithPath: "\(root)/tool/m7/tone_xing.mp3"))
    let whole = try parse(xing, kind: "mp3", chunk: xing.count)
    precondition(whole.0 > 0 && whole.2?.rate == 24000 && whole.2?.channels == 1)
    for chunk in [1, 17, 64, 191, 192, 193, 223, 224, 225, 389, 511, 512, 513, 543, 544, 545] {
      let split = try parse(xing, kind: "mp3", chunk: chunk)
      precondition(split == whole, "Xing packet mismatch for chunk \(chunk)")
    }
    print(String(decoding: try JSONSerialization.data(withJSONObject: ["os": ProcessInfo.processInfo.operatingSystemVersionString,
      "scope": "Production AudioFileStream adapter: packets, ownership, wraparound, EOF semantics; no playback", "cases": rows], options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
  }
}
