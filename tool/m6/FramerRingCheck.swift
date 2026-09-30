import Foundation

@main struct FramerRingCheck {
  static func main() throws {
    // Small odd capacities force headers and payloads to wrap at every position.
    for capacity in 31...67 {
      for crc in [false, true] {
        var source = Data([99, 98, 97])
        var expected: [Data] = []
        for i in 0..<200 {
          let payload = Data((0..<(1 + i % 21)).map { UInt8(($0 * 17 + i) & 255) })
          let length = payload.count + (crc ? 9 : 7)
          source.append(contentsOf: [255, crc ? 240 : 241, 88, 64,
                                     UInt8(length >> 3), UInt8((length & 7) << 5 | 31), 252])
          if crc { source.append(contentsOf: [0, 0]) }
          source.append(payload)
          expected.append(payload)
        }
        let parser = CompressedFramer(kind: "adts", capacity: capacity)
        var actual: [Data] = []
        var offset = 3
        var step = 0
        while offset < source.count {
          precondition(parser.append(source, offset: offset, limit: 0) == 0)
          precondition(parser.append(source, offset: offset, limit: -1) == 0)
          let n = parser.append(source, offset: offset, limit: 1 + step % 47)
          precondition(n > 0)
          offset += n
          step += 1
          precondition(parser.size <= capacity)
          while let packet = try parser.next(eof: false) { actual.append(packet.bytes) }
        }
        let tail = try parser.next(eof: true)
        precondition(tail == nil)
        precondition(parser.size == 0)
        parser.clear()
        // Keep every packet until the ring has been overwritten many times and freed.
        precondition(actual == expected)
      }
    }
    // The parser copies input immediately, and Data slices need not start at zero.
    let parser = CompressedFramer(kind: "adts", capacity: 31)
    var input = Data([99, 255, 241, 88, 64, 1, 31, 252, 42]).dropFirst()
    precondition(parser.append(input, offset: 0) == 8)
    input[input.startIndex + 7] = 0
    let packet = try parser.next(eof: true)!
    parser.clear()
    precondition(packet.bytes == Data([42]))
    print("ring: 74 wrap/CRC/capacity/retained-output cases and sliced-input ownership passed")
  }
}
