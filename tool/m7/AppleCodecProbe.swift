import AVFoundation
import Foundation

@main
struct AppleCodecProbe {
  static func main() throws {
    var report = try NativeAudioCapabilities.message()
    var converters: [[String: Any]] = []
    for (name, id, frames) in [("mp3", kAudioFormatMPEGLayer3, 1152), ("aac", kAudioFormatMPEG4AAC, 1024), ("opus", kAudioFormatOpus, 960)] {
      for channels in [1, 2] {
        var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: id,
          mFormatFlags: id == kAudioFormatMPEG4AAC ? 2 : 0, mBytesPerPacket: 0,
          mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        let input = AVAudioFormat(streamDescription: &asbd)
        let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000,
          channels: AVAudioChannelCount(channels), interleaved: true)!
        let converter = input.flatMap { AVAudioConverter(from: $0, to: output) }
        converters.append(["codec": name, "channels": channels, "sampleRate": 48000,
          "converterCreated": converter != nil])
      }
    }
    report["converterProbes"] = converters
    report["scope"] = "Enumeration and converter construction only; no packets decoded or audio output opened."
    let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
  }
}
