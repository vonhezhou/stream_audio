import Foundation

// Identical finite workload for Allocations. Keep stdout with the trace to
// verify both binaries finished the same work before comparing event counts.
@main struct FramerAllocationCheck {
  static func main() throws {
    let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
    let data = try Data(contentsOf: fixture)
    precondition(["aac", "mp3"].contains(fixture.pathExtension))
    let kind = fixture.pathExtension == "mp3" ? "mp3" : "adts"
    let rounds = Int(CommandLine.arguments[2])!
    precondition(rounds > 0)
    var count = 0
    var checksum: UInt64 = 0
    for _ in 0..<rounds {
      #if LEGACY_FRAMER
      let parser = CompressedFramer(kind: kind, capacity: 8192)
      #else
      let parser = AppleStreamParser(kind: kind, capacity: 8192)
      #endif
      precondition(parser.append(data, offset: 0) == data.count)
      while let packet = try parser.next(eof: true) {
        count += 1
        checksum &+= UInt64(packet.bytes.count)
        checksum &+= UInt64(packet.bytes.first!) + UInt64(packet.bytes.last!)
      }
    }
    precondition(count >= rounds)
    print("ALLOCATION_WORKLOAD rounds=\(rounds) packets=\(count) checksum=\(checksum)")
  }
}
