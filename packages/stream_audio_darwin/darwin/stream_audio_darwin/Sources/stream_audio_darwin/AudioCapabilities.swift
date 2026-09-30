import AudioToolbox
import Foundation

/// Codec enumeration only: it neither creates an output nor activates a session.
enum NativeAudioCapabilities {
  static func message() throws -> [String: Any] {
    var size: UInt32 = 0
    var status = AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &size)
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    var formats = [AudioFormatID](repeating: 0, count: Int(size) / MemoryLayout<AudioFormatID>.size)
    if !formats.isEmpty {
      status = formats.withUnsafeMutableBytes {
        AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &size, $0.baseAddress!)
      }
      guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
    let names: [(AudioFormatID, String)] = [(kAudioFormatMPEGLayer3, "mp3"), (kAudioFormatMPEG4AAC, "aac"), (kAudioFormatOpus, "opus")]
    let decoders = names.filter { formats.contains($0.0) }.map { $0.1 }
    var inputs = ["pcm", "opusPackets", "oggOpus"]
    if decoders.contains("mp3") { inputs.append("mp3") }
    if decoders.contains("aac") { inputs.append(contentsOf: ["adts", "aacPackets"]) }
    #if os(iOS)
    let platform = "ios"
    #else
    let platform = "macos"
    #endif
    return ["version": 1, "platform": platform,
      "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
      "inputs": inputs, "systemDecoders": decoders, "softwareDecoders": ["opus"]]
  }
}
