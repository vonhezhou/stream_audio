import Foundation

struct StreamFailure: Error { let code: String; let message: String }
struct EncodedFormat: Equatable { let rate: Int; let channels: Int; let samples: Int; var aacIndex: Int = -1 }
struct EncodedPacket { let bytes: Data; let format: EncodedFormat }

/// Strict framing, with incremental ID3 skipping and no silent resynchronization.
final class CompressedFramer {
  private let kind: String
  let capacity: Int
  private var ring: [UInt8]
  private(set) var size = 0
  private var head = 0
  private var skip = 0
  private var leading = true
  private var trailer = false
  private(set) var format: EncodedFormat?
  init(kind: String, capacity: Int) { self.kind = kind; self.capacity = capacity; ring = [UInt8](repeating: 0, count: capacity) }
  func append(_ bytes: Data, offset: Int, limit: Int = Int.max) -> Int {
    let count = min(bytes.count - offset, capacity - size, max(0, limit))
    guard count > 0 else { return 0 }
    let tail = (head + size) % capacity
    if count == 1 {
      ring[tail] = bytes[bytes.startIndex + offset]
      size += 1
      return 1
    }
    let first = min(count, capacity - tail)
    // At most two contiguous copies, including wraparound. The ring still owns
    // its input; no pointer escapes either scoped buffer access.
    bytes.withUnsafeBytes { source in
      ring.withUnsafeMutableBytes { target in
        target.baseAddress!.advanced(by: tail).copyMemory(
          from: source.baseAddress!.advanced(by: offset), byteCount: first)
        if first < count {
          target.baseAddress!.copyMemory(
            from: source.baseAddress!.advanced(by: offset + first), byteCount: count - first)
        }
      }
    }
    size += count; return count
  }
  func clear() { ring.removeAll(); size = 0; skip = 0 }
  private func b(_ i: Int) -> Int { Int(ring[(head + i) % capacity]) }
  private func drop(_ n: Int) { head = (head + n) % capacity; size -= n }
  private func bad(_ message: String) -> StreamFailure { StreamFailure(code: "malformedInput", message: message) }
  private func unsupported(_ message: String) -> StreamFailure { StreamFailure(code: "unsupportedFormat", message: message) }
  private func need(_ n: Int, eof: Bool) throws -> Bool {
    if size >= n { return true }
    if eof && size > 0 { throw StreamFailure(code: "truncatedInput", message: "Incomplete encoded frame/header") }
    return false
  }
  func next(eof: Bool) throws -> EncodedPacket? {
    while true {
      if skip > 0 {
        let n = min(size, skip); drop(n); skip -= n
        if skip > 0 {
          if eof { throw StreamFailure(code: "truncatedInput", message: "Incomplete metadata") }
          return nil
        }
      }
      if size == 0 { return nil }
      if trailer { throw bad("Bytes after ID3v1 trailer") }
      if try !need(3, eof: eof) { return nil }
      if kind == "mp3" && leading && b(0) == 73 && b(1) == 68 && b(2) == 51 {
        if try !need(10, eof: eof) { return nil }
        let version = b(3), flags = b(5)
        if !(2...4).contains(version) || b(4) == 255 { throw unsupported("Unsupported ID3 version") }
        if (6...9).contains(where: { b($0) >= 128 }) { throw bad("Invalid ID3 synchsafe size") }
        let length = (b(6) << 21) | (b(7) << 14) | (b(8) << 7) | b(9)
        if length > 16 * 1024 * 1024 { throw unsupported("ID3 tag exceeds 16 MiB") }
        skip = 10 + length + (version == 4 && flags & 16 != 0 ? 10 : 0)
        continue
      }
      if kind == "mp3" && !leading && b(0) == 84 && b(1) == 65 && b(2) == 71 {
        skip = 128; trailer = true; continue
      }
      let f: EncodedFormat
      let length: Int
      var header = 0
      if kind == "adts" {
        if try !need(7, eof: eof) { return nil }
        if b(0) != 255 || b(1) & 0xf6 != 0xf0 { throw bad("Invalid ADTS sync/layer") }
        let index = (b(2) >> 2) & 15, channels = ((b(2) & 1) << 2) | (b(3) >> 6)
        if b(2) >> 6 != 1 || index > 12 || !(1...2).contains(channels) || b(6) & 3 != 0 {
          throw unsupported("Requires AAC-LC, explicit mono/stereo, one raw block")
        }
        let rates = [96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000,7350]
        if rates[index] < 8000 { throw unsupported("Sample rate below output minimum") }
        header = b(1) & 1 == 1 ? 7 : 9
        length = ((b(3) & 3) << 11) | (b(4) << 3) | (b(5) >> 5)
        if length <= header { throw bad("Empty ADTS frame") }
        f = EncodedFormat(rate: rates[index], channels: channels, samples: 1024, aacIndex: index)
      } else {
        if try !need(4, eof: eof) { return nil }
        if b(0) != 255 || b(1) & 0xe0 != 0xe0 { throw bad("Invalid MP3 sync") }
        let version = (b(1) >> 3) & 3
        if version == 1 || (b(1) >> 1) & 3 != 1 { throw unsupported("Requires MPEG Layer III") }
        let bitrate = b(2) >> 4, index = (b(2) >> 2) & 3
        if bitrate == 0 { throw unsupported("Free-format MP3 is unsupported") }
        if bitrate == 15 || index == 3 || b(3) & 3 == 2 { throw bad("Reserved MP3 header") }
        let rate = [44100,48000,32000][index] / (version == 3 ? 1 : version == 2 ? 2 : 4)
        let table = version == 3 ? [0,32,40,48,56,64,80,96,112,128,160,192,224,256,320] : [0,8,16,24,32,40,48,56,64,80,96,112,128,144,160]
        length = (version == 3 ? 144000 : 72000) * table[bitrate] / rate + ((b(2) >> 1) & 1)
        f = EncodedFormat(rate: rate, channels: b(3) >> 6 == 3 ? 1 : 2, samples: version == 3 ? 1152 : 576)
      }
      if try !need(length, eof: eof) { return nil }
      if let format = format, format != f { throw unsupported("Stream format changed") }
      format = f; leading = false
      let start = (head + header) % capacity
      let count = length - header
      let first = min(count, capacity - start)
      // Copy directly into owned Data without a temporary mapped byte array.
      var packet = Data(count: count)
      packet.withUnsafeMutableBytes { target in
        ring.withUnsafeBytes { source in
          target.baseAddress!.copyMemory(
            from: source.baseAddress!.advanced(by: start), byteCount: first)
          if first < count {
            target.baseAddress!.advanced(by: first).copyMemory(
              from: source.baseAddress!, byteCount: count - first)
          }
        }
      }
      drop(length)
      return EncodedPacket(bytes: packet, format: f)
    }
  }
}
