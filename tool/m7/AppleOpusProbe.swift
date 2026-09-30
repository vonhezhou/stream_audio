import AVFoundation
import Foundation

@main
struct AppleOpusProbe {
  static func main() throws {
    let file = CommandLine.arguments[1]
    let channels = UInt32(CommandLine.arguments[2])!
    let data = try Data(contentsOf: URL(fileURLWithPath: file))
    var packets: [Data] = []
    var offset = 0
    // Probe-local length-prefixed packet fixture; not an audio container parser.
    while offset < data.count {
      guard offset + 2 <= data.count else { fatalError("Truncated probe length") }
      let count = Int(data[offset]) | Int(data[offset + 1]) << 8
      offset += 2
      guard count > 0, offset + count <= data.count else { fatalError("Truncated probe packet") }
      packets.append(data.subdata(in: offset..<(offset + count))); offset += count
    }
    var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus,
      mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0,
      mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
    let input = AVAudioFormat(streamDescription: &asbd)!
    let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: channels, interleaved: true)!
    guard let converter = AVAudioConverter(from: input, to: output) else { fatalError("No Opus converter") }
    converter.primeMethod = .none
    var index = 0
    var frames = 0
    var peak = 0
    var statuses: [Int] = []
    var failure: String?
    var ended = false
    for _ in 0..<100 {
      let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 4096)!
      var error: NSError?
      let status = converter.convert(to: pcm, error: &error) { _, state in
        guard index < packets.count else { state.pointee = .endOfStream; return nil }
        let packet = packets[index]; index += 1
        let buffer = AVAudioCompressedBuffer(format: input, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { buffer.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
        buffer.packetCount = 1; buffer.byteLength = UInt32(packet.count)
        buffer.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 960, mDataByteSize: UInt32(packet.count))
        state.pointee = .haveData; return buffer
      }
      statuses.append(Int(status.rawValue))
      frames += Int(pcm.frameLength)
      if let samples = pcm.int16ChannelData {
        for i in 0..<(Int(pcm.frameLength) * Int(channels)) { peak = max(peak, abs(Int(samples[0][i]))) }
      }
      if status == .error { failure = String(describing: error); break }
      if status == .endOfStream { ended = true; break }
    }
    let report: [String: Any] = ["os": ProcessInfo.processInfo.operatingSystemVersionString,
      "channels": channels, "sampleRate": 48000, "packets": packets.count, "consumedPackets": index,
      "decodedFrames": frames, "expectedPacketFrames": packets.count * 960,
      "primeLeadingFrames": converter.primeInfo.leadingFrames, "primeTrailingFrames": converter.primeInfo.trailingFrames,
      "pcmPeak": peak, "ended": ended, "error": failure ?? "",
      "statuses": statuses, "scope": "Synthetic raw Opus packets; no Ogg/WebM, pre-skip trimming or playback validation"]
    print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
  }
}
