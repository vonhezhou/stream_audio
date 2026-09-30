import AudioToolbox
import Foundation

private final class Probe {
  var stream: AudioFileStreamID?
  var packetCount = 0
  var byteCount = 0
  var hash: UInt64 = 14695981039346656037
  var description: AudioStreamBasicDescription?
  var properties: [UInt32] = []

  init(hint: AudioFileTypeID) throws {
    let opaque = Unmanaged.passUnretained(self).toOpaque()
    let status = AudioFileStreamOpen(opaque, { context, stream, property, _ in
      let probe = Unmanaged<Probe>.fromOpaque(context).takeUnretainedValue()
      probe.properties.append(property)
      if property == kAudioFileStreamProperty_DataFormat {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        if AudioFileStreamGetProperty(stream, property, &size, &format) == noErr { probe.description = format }
      }
    }, { context, bytes, count, data, _ in
      let probe = Unmanaged<Probe>.fromOpaque(context).takeUnretainedValue()
      probe.packetCount += Int(count)
      probe.byteCount += Int(bytes)
      for byte in UnsafeRawBufferPointer(start: data, count: Int(bytes)) { probe.hash = (probe.hash ^ UInt64(byte)) &* 1099511628211 }
    }, hint, &stream)
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
  }
  deinit { if let stream = stream { AudioFileStreamClose(stream) } }
  func parse(_ data: Data, chunk: Int) -> [String: Any] {
    var status: OSStatus = 0
    var offset = 0
    while offset < data.count && status == noErr {
      let count = min(chunk, data.count - offset)
      status = data.withUnsafeBytes {
        AudioFileStreamParseBytes(stream!, UInt32(count), $0.baseAddress!.advanced(by: offset), [])
      }
      offset += count
    }
    let beforeFlush = packetCount
    let flushStatus = AudioFileStreamParseBytes(stream!, 0, nil, [])
    return ["parseStatus": status, "flushStatus": flushStatus, "packets": packetCount,
      "packetsBeforeFlush": beforeFlush, "packetBytes": byteCount, "hash": String(hash),
      "rate": description?.mSampleRate ?? 0, "channels": description?.mChannelsPerFrame ?? 0]
  }
}

@main
struct AppleParserProbe {
  static func main() throws {
    let root = CommandLine.arguments.dropFirst().first ?? "."
    var rows: [[String: Any]] = []
    for filename in ["tone.mp3", "tone_stereo.mp3", "tone.aac", "tone_stereo.aac"] {
      let data = try Data(contentsOf: URL(fileURLWithPath: "\(root)/example/assets/audio/\(filename)"))
      for variant in ["complete", "truncated"] {
        let bytes = variant == "complete" ? data : Data(data.dropLast())
        for chunk in [1, 17, 511, 8192] {
          let probe = try Probe(hint: filename.hasSuffix("mp3") ? kAudioFileMP3Type : kAudioFileAAC_ADTSType)
          var row = probe.parse(bytes, chunk: chunk)
          row["fixture"] = filename; row["variant"] = variant; row["chunk"] = chunk
          rows.append(row)
        }
      }
    }
    let report: [String: Any] = ["os": ProcessInfo.processInfo.operatingSystemVersionString,
      "scope": "AudioFileStream parse/EOF semantics only; no decoder or output", "results": rows]
    print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
  }
}
