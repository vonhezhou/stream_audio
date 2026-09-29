import Foundation
@main struct AacCheck {
  static func main() throws {
    let mono = try AacConfig.parse(Data([0x13, 0x08]))
    precondition(mono.rate == 24000 && mono.channels == 1 && mono.samples == 1024)
    let stereo = try AacConfig.parse(Data([0x11, 0x90]))
    precondition(stereo.rate == 48000 && stereo.channels == 2)
    for bits in [0x2b08, 0x130c, 0x1788, 0x1300, 0x1318, 0x1608] {
      do { _ = try AacConfig.parse(Data([UInt8(bits >> 8), UInt8(bits & 255)])); fatalError("Accepted ASC") }
      catch let e as StreamFailure { precondition(e.code == "unsupportedFormat") }
    }
    do { _ = try AacConfig.parse(Data([0x13])); fatalError("Truncated ASC") }
    catch let e as StreamFailure { precondition(e.code == "invalidInput") }
    let q = AacPacketQueue()
    precondition(q.offer(Data([1,2]), budget: 3)); precondition(!q.offer(Data([3,4]), budget: 3))
    precondition(q.offer(Data([3]), budget: 3)); precondition(q.bytes == 3)
    precondition(q.poll() == Data([1,2])); precondition(q.poll() == Data([3]))
    for _ in 0..<3 {
      for i in 0..<1024 { precondition(q.offer(Data([UInt8(i & 255)]), budget: 2048)) }
      precondition(!q.offer(Data([0]), budget: 2048))
      for i in 0..<1024 { precondition(q.poll() == Data([UInt8(i & 255)])) }
    }
    _ = q.offer(Data([1]), budget: 3); q.clear(); precondition(q.bytes == 0 && q.poll() == nil)
    print("AAC ASC validation and bounded packet queue checks passed")
  }
}
