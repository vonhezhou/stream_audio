import Foundation

@main struct FramerCheck {
  static func packets(_ data: Data, kind: String, chunk: Int) throws -> [Data] {
    let parser = CompressedFramer(kind: kind, capacity: 8192)
    var output: [Data] = []
    var offset = 0
    while offset < data.count {
      let block = data.subdata(in: offset..<min(data.count, offset + chunk))
      var used = 0
      while used < block.count {
        used += parser.append(block, offset: used)
        while let packet = try parser.next(eof: false) { output.append(packet.bytes) }
      }
      offset += block.count
    }
    while let packet = try parser.next(eof: true) { output.append(packet.bytes) }
    return output
  }
  static func main() throws {
    let root = CommandLine.arguments[1]
    for (kind, ext) in [("mp3", "mp3"), ("adts", "aac")] {
      let data = try Data(contentsOf: URL(fileURLWithPath: "\(root)/example/assets/audio/tone.\(ext)"))
      let baseline = try packets(data, kind: kind, chunk: data.count)
      precondition(!baseline.isEmpty)
      for chunk in [1, 2, 7, 17, 511, 8192] { let actual = try packets(data, kind: kind, chunk: chunk); precondition(actual == baseline) }
      do { _ = try packets(data.dropLast(), kind: kind, chunk: 1); fatalError("Truncation accepted") }
      catch let e as StreamFailure { precondition(e.code == "truncatedInput") }
      if kind == "mp3" {
        var tag = Data(repeating: 0, count: 20010)
        tag.replaceSubrange(0..<3, with: [73, 68, 51]); tag[3] = 3
        tag[7] = 1; tag[8] = 28; tag[9] = 32
        let tagged = try packets(tag + data, kind: kind, chunk: 17)
        precondition(tagged == baseline)
      }
      print("\(kind): \(baseline.count) packets, 7 chunk sizes identical; truncated EOF rejected")
    }
  }
}
