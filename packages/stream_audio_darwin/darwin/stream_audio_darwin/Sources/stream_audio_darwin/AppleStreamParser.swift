import AudioToolbox
import Foundation

/// AudioFileStream owns all codec/tag syntax. This adapter owns byte buffering,
/// callback memory, resource limits, and the distinction between starvation/EOF.
/// All methods and synchronous system callbacks run on the codec queue.
final class AppleStreamParser {
  let capacity: Int
  private let kind: String
  private var ring: [UInt8]
  private var head = 0
  private var buffered = 0
  private var queued: [EncodedPacket] = []
  private var queuedIndex = 0
  private var queuedBytes = 0
  private var stream: AudioFileStreamID?
  #if MP3_EXPORT_PROBE
  var probeStream: AudioFileStreamID? { stream }
  #endif
  private var failure: StreamFailure?
  private var finished = false
  private var received = false
  private var produced = false
  private(set) var format: EncodedFormat?
  private(set) var description: AudioStreamBasicDescription?
  private(set) var cookie: Data?
  var size: Int { buffered + queuedBytes }

  init(kind: String, capacity: Int) {
    self.kind = kind; self.capacity = capacity
    ring = [UInt8](repeating: 0, count: capacity)
  }
  deinit { clear() }

  func append(_ data: Data, offset: Int, limit: Int = Int.max) -> Int {
    let count = min(data.count - offset, max(0, capacity - size), max(0, limit))
    guard count > 0, !finished else { return 0 }
    let tail = (head + buffered) % capacity
    let first = min(count, capacity - tail)
    data.withUnsafeBytes { source in
      ring.withUnsafeMutableBytes { target in
        target.baseAddress!.advanced(by: tail).copyMemory(from: source.baseAddress!.advanced(by: offset), byteCount: first)
        target.baseAddress!.copyMemory(from: source.baseAddress!.advanced(by: offset + first), byteCount: count - first)
      }
    }
    buffered += count; received = true
    return count
  }

  func clear() {
    if let stream = stream { AudioFileStreamClose(stream) }
    stream = nil; ring.removeAll(); queued.removeAll()
    buffered = 0; queuedBytes = 0; queuedIndex = 0; finished = true
  }

  private func open() throws {
    if stream != nil { return }
    let status = AudioFileStreamOpen(Unmanaged.passUnretained(self).toOpaque(), { context, stream, property, _ in
      Unmanaged<AppleStreamParser>.fromOpaque(context).takeUnretainedValue().property(stream, property)
    }, { context, bytes, count, data, descriptions in
      Unmanaged<AppleStreamParser>.fromOpaque(context).takeUnretainedValue().packets(bytes, count, data, descriptions)
    }, kind == "mp3" ? kAudioFileMP3Type : kAudioFileAAC_ADTSType, &stream)
    if status != noErr { throw StreamFailure(code: "unsupportedFormat", message: "AudioFileStream open: \(status)") }
  }

  private func property(_ stream: AudioFileStreamID, _ property: AudioFileStreamPropertyID) {
    if failure != nil { return }
    if property == kAudioFileStreamProperty_DataFormat {
      var value = AudioStreamBasicDescription()
      var bytes = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
      let status = AudioFileStreamGetProperty(stream, property, &bytes, &value)
      guard status == noErr, value.mSampleRate.isFinite, (8000...192000).contains(value.mSampleRate),
        (1...2).contains(value.mChannelsPerFrame), value.mFramesPerPacket > 0,
        value.mFormatID == (kind == "mp3" ? kAudioFormatMPEGLayer3 : kAudioFormatMPEG4AAC) else {
        failure = StreamFailure(code: "unsupportedFormat", message: "Unsupported native stream description: \(status)"); return
      }
      let next = EncodedFormat(rate: Int(value.mSampleRate), channels: Int(value.mChannelsPerFrame), samples: Int(value.mFramesPerPacket))
      if let old = description, old.mSampleRate != value.mSampleRate || old.mChannelsPerFrame != value.mChannelsPerFrame ||
        old.mFormatID != value.mFormatID || old.mFormatFlags != value.mFormatFlags || old.mFramesPerPacket != value.mFramesPerPacket {
        failure = StreamFailure(code: "unsupportedFormat", message: "Stream format changed"); return
      }
      description = value; format = next
    }
    if property == kAudioFileStreamProperty_ReadyToProducePackets || property == kAudioFileStreamProperty_MagicCookieData {
      var bytes: UInt32 = 0
      var writable: DarwinBoolean = false
      if AudioFileStreamGetPropertyInfo(stream, kAudioFileStreamProperty_MagicCookieData, &bytes, &writable) == noErr, bytes > 0 {
        guard bytes <= 65536 else { failure = StreamFailure(code: "inputTooLarge", message: "Decoder configuration exceeds 64 KiB"); return }
        var data = Data(count: Int(bytes))
        let status = data.withUnsafeMutableBytes { AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_MagicCookieData, &bytes, $0.baseAddress!) }
        if status == noErr { cookie = data }
        else { failure = StreamFailure(code: "malformedInput", message: "Cannot read decoder configuration: \(status)") }
      }
    }
  }

  private func packets(_ bytes: UInt32, _ count: UInt32, _ data: UnsafeRawPointer, _ descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?) {
    guard failure == nil else { return }
    guard let format = format, count > 0, count <= 4096, bytes <= 65536,
      queued.count - queuedIndex + Int(count) <= 4096, queuedBytes + Int(bytes) <= 65536 else {
      failure = StreamFailure(code: "inputTooLarge", message: "Native parser callback exceeds bounded packet queue"); return
    }
    for i in 0..<Int(count) {
      let offset: Int, length: Int
      if let descriptions = descriptions {
        let packet = descriptions[i]
        guard packet.mStartOffset >= 0, packet.mStartOffset <= Int64(bytes) else {
          failure = StreamFailure(code: "malformedInput", message: "Invalid native packet offset"); return
        }
        offset = Int(packet.mStartOffset); length = Int(packet.mDataByteSize)
      } else {
        guard bytes % count == 0 else { failure = StreamFailure(code: "malformedInput", message: "Missing native packet descriptions"); return }
        length = Int(bytes / count); offset = i * length
      }
      guard length > 0, length <= Int(bytes) - offset else {
        failure = StreamFailure(code: "malformedInput", message: "Invalid native packet length"); return
      }
      queued.append(EncodedPacket(bytes: Data(bytes: data.advanced(by: offset), count: length), format: format))
      queuedBytes += length; produced = true
    }
  }

  func next(eof: Bool) throws -> EncodedPacket? {
    while true {
      if let failure = failure { throw failure }
      if queuedIndex < queued.count {
        let packet = queued[queuedIndex]; queuedIndex += 1; queuedBytes -= packet.bytes.count
        if queuedIndex == queued.count { queued.removeAll(keepingCapacity: true); queuedIndex = 0 }
        return packet
      }
      if finished { return nil }
      // MP3 首次解析的字节数会影响 AudioFileStream 对 Xing 帧的处理，
      // 甚至使同一文件被误判为不支持。固定送入批量，仅在 EOF 提交余数。
      // ADTS 保留原有的小块合并策略。
      let batch = min(512, capacity)
      if !eof && buffered < (kind == "mp3" ? batch : 64) { return nil }
      try open()
      if buffered == 0 {
        if !eof { return nil }
        finished = true
        let status = AudioFileStreamParseBytes(stream!, 0, nil, [])
        if status != noErr { throw StreamFailure(code: "malformedInput", message: "AudioFileStream EOF: \(status)") }
        if let failure = failure { throw failure }
        if received && !produced { throw StreamFailure(code: "malformedInput", message: "No decodable packets") }
        continue
      }
      let count = min(batch, eof || kind == "mp3" ? buffered : buffered - 32)
      var data = [UInt8](repeating: 0, count: count)
      let first = min(count, capacity - head)
      data.withUnsafeMutableBytes { target in
        ring.withUnsafeBytes { source in
          target.baseAddress!.copyMemory(from: source.baseAddress!.advanced(by: head), byteCount: first)
          target.baseAddress!.advanced(by: first).copyMemory(from: source.baseAddress!, byteCount: count - first)
        }
      }
      head = (head + count) % capacity; buffered -= count
      let status = data.withUnsafeBytes { AudioFileStreamParseBytes(stream!, UInt32(count), $0.baseAddress, []) }
      if status != noErr { throw StreamFailure(code: "malformedInput", message: "AudioFileStream parse: \(status)") }
    }
  }
}
