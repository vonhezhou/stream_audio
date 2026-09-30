import Foundation

// Identical finite workload for Allocations. Keep stdout with the trace to
// verify both binaries finished the same work before comparing event counts.
@main struct FramerAllocationCheck {
  static func main() throws {
    let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    let rounds = Int(CommandLine.arguments[2])!
    precondition(rounds > 0)
    var count = 0
    var checksum: UInt64 = 0
    for _ in 0..<rounds {
      let parser = CompressedFramer(kind: "adts", capacity: 8192)
      precondition(parser.append(data, offset: 0) == data.count)
      while let packet = try parser.next(eof: true) {
        count += 1
        checksum &+= UInt64(packet.bytes.count)
        checksum &+= UInt64(packet.bytes.first!) + UInt64(packet.bytes.last!)
      }
    }
    print("ALLOCATION_WORKLOAD rounds=\(rounds) packets=\(count) checksum=\(checksum)")
  }
}
