import Foundation

enum AacConfig {
  static func parse(_ asc: Data?) throws -> EncodedFormat {
    guard let asc = asc, asc.count >= 2 else { throw StreamFailure(code: "invalidInput", message: "Missing or truncated ASC") }
    guard asc.count == 2 else { throw StreamFailure(code: "unsupportedFormat", message: "Requires canonical two-byte AAC-LC ASC") }
    let bits = Int(asc[0]) << 8 | Int(asc[1])
    let objectType = bits >> 11, index = (bits >> 7) & 15, channels = (bits >> 3) & 15
    guard objectType == 2, index <= 11, (1...2).contains(channels), bits & 7 == 0 else {
      throw StreamFailure(code: "unsupportedFormat", message: "Requires AAC-LC, indexed 8-96 kHz, mono/stereo, 1024 samples, no extensions")
    }
    let rates = [96000,88200,64000,48000,44100,32000,24000,22050,16000,12000,11025,8000]
    return EncodedFormat(rate: rates[index], channels: channels, samples: 1024, aacIndex: index)
  }
}

final class AacPacketQueue {
  private var packets = [Data?](repeating: nil, count: 1024)
  private var head = 0
  private var count = 0
  private(set) var bytes = 0
  func offer(_ packet: Data, budget: Int) -> Bool {
    guard count < packets.count, bytes + packet.count <= budget else { return false }
    packets[(head + count) % packets.count] = packet; count += 1; bytes += packet.count; return true
  }
  func poll() -> Data? {
    guard count > 0, let packet = packets[head] else { return nil }
    packets[head] = nil; head = (head + 1) % packets.count; count -= 1; bytes -= packet.count
    return packet
  }
  func clear() { packets = [Data?](repeating: nil, count: 1024); count = 0; head = 0; bytes = 0 }
}
