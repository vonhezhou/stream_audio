import Foundation
import AVFoundation
#if !COCOAPODS && canImport(StreamAudioOpus)
import StreamAudioOpus
#endif
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

final class CompressedOutput: NativeOutput {
  private let queue = DispatchQueue(label: "dev.streamaudio.codec")
  private let generation: Int64
  private let config: [String: Any]
  private let event: ([String: Any]) -> Void
  private let kind: String
  private let maxWrite: Int
  private let capacity: Int
  private let maxPackets: Int
  private let rawFormat: EncodedFormat?
  private let packets = AacPacketQueue()
  private var pendingPackets: ([Data], FlutterResult)?
  private let parser: AppleStreamParser
  private var pending: (Data, FlutterResult)?
  private var offset = 0
  private var writeBusy = false // Flutter main thread
  private var closed = false
  private var ended = false
  private var paused: Bool
  private var timer: DispatchSourceTimer?
  private var oggDecoder: OpaquePointer?
  private var oggSamples = [Int16]()
  private var oggPending: (Data, EncodedFormat)?
  private var oggEnded = false
  private var opusDecoder: UnsafeMutableRawPointer?
  private var opusSamples = [Int16]()
  private var converter: AVAudioConverter?
  private var inputFormat: AVAudioFormat?
  private var outputFormat: AVAudioFormat?
  private var packet: EncodedPacket?
  private var pcm: PcmOutput? // main thread
  private var pcmOpening = false
  private var pcmReady = false
  private var transferring = false
  private var decodedFrames: Int64 = 0
  private var hash: UInt32 = 2166136261
  private var peak = 0
  private var terminalSent = false // main thread
  private var diagnostics: [String: Any] = [:] // main thread
  private var decoderEnded = false
  private let progress = OutputGuard()
  private var eofForwarded = false
  private var pcmClosing = false // main thread
  private var closeWaiters: [() -> Void] = []

  init(generation: Int64, config: [String: Any], event: @escaping ([String: Any]) -> Void) {
    self.generation = generation; self.config = config; self.event = event
    kind = (config["input"] as! [String: Any])["kind"] as! String
    let limits = config["buffers"] as! [String: Any]
    maxWrite = (limits["maxWriteBytes"] as! NSNumber).intValue
    capacity = (limits["inputCapacityBytes"] as! NSNumber).intValue
    maxPackets = (limits["maxPacketsPerWrite"] as! NSNumber).intValue
    rawFormat = kind == "aacPackets" ? try! AacConfig.parse(((config["input"] as! [String: Any])["asc"] as? FlutterStandardTypedData)?.data) : kind == "opusPackets" ? EncodedFormat(rate: 48000, channels: ((config["input"] as! [String: Any])["channels"] as! NSNumber).intValue, samples: 0) : nil
    parser = AppleStreamParser(kind: kind, capacity: rawFormat != nil || kind == "oggOpus" ? 1 : capacity)
    paused = config["startPaused"] as? Bool ?? false
  }
  static func validate(_ config: [String: Any]) -> String? {
    guard let kind = (config["input"] as? [String: Any])?["kind"] as? String, ["mp3", "adts", "aacPackets", "opusPackets", "oggOpus"].contains(kind) else { return "unsupportedFormat" }
    var raw: EncodedFormat?
    do { if kind == "aacPackets" { raw = try AacConfig.parse(((config["input"] as? [String: Any])?["asc"] as? FlutterStandardTypedData)?.data) } }
    catch let e as StreamFailure { return e.code } catch { return "invalidInput" }
    if kind == "opusPackets" {
      guard let channels = (config["input"] as? [String: Any])?["channels"] as? NSNumber,
        (1...2).contains(channels.intValue) else { return "invalidInput" }
      raw = EncodedFormat(rate: 48000, channels: channels.intValue, samples: 0)
    }
    guard let count = (config["buffers"] as? [String: Any])?["maxPacketsPerWrite"] as? NSNumber, (1...1024).contains(count.intValue) else { return "invalidInput" }
    var copy = config
    copy["input"] = ["kind": "pcm", "sampleRate": raw?.rate ?? 24000, "channels": raw?.channels ?? 2, "sampleFormat": "s16le", "layout": "interleaved"]
    if let error = PcmOutput.validate(copy) { return error }
    guard let limits = config["buffers"] as? [String: Any], (limits["inputCapacityBytes"] as? NSNumber)?.intValue ?? 0 >= (kind == "opusPackets" ? 65536 : 8192) else { return "invalidInput" }
    return nil
  }
  func open(_ result: @escaping FlutterResult) {
    result(nil)
    queue.async { [self] in
      if kind == "oggOpus" {
        oggDecoder = sa_ogg_create(Int32(capacity))
        guard oggDecoder != nil else { fail("nativeFailure", "Cannot create Ogg decoder"); return }
        oggSamples = [Int16](repeating: 0, count: 5760 * 2)
      }
      snapshot(paused ? "paused" : "buffering")
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now(), repeating: .milliseconds(5))
      timer.setEventHandler { [weak self] in self?.safelyPump() }
      self.timer = timer; timer.resume()
    }
  }
  func call(_ method: String, bytes: Data?, result incoming: @escaping FlutterResult) {
    if method == "write" {
      guard rawFormat == nil else { incoming(FlutterError(code: "invalidInput", message: "Use writePackets for packet input", details: nil)); return }
      guard let bytes = bytes, bytes.count <= maxWrite else { incoming(FlutterError(code: bytes == nil ? "invalidInput" : "inputTooLarge", message: "Invalid encoded write", details: nil)); return }
      guard !writeBusy else { incoming(FlutterError(code: "busy", message: "Write pending", details: nil)); return }
      writeBusy = true
    }
    let result: FlutterResult = { value in if method == "write" { self.writeBusy = false }; incoming(value) }
    queue.async { [self] in
      if closed { reply(result, code: "inputClosed", message: "Stream ended"); return }
      switch method {
      case "write":
        if ended { reply(result, code: "inputClosed", message: "EOF accepted"); return }
        pending = (bytes!, result); admit()
      case "endInput":
        if pending != nil || pendingPackets != nil { reply(result, code: "busy", message: "Write pending"); return }
        ended = true; reply(result)
      case "pause", "resume":
        paused = method == "pause"
        let state = paused ? "paused" : "buffering"
        DispatchQueue.main.async { [self] in
          if let pcm = pcm { pcm.call(method, bytes: nil, result: result) }
          else { result(nil); snapshot(state) }
        }
      default: reply(result, code: "invalidInput", message: "Encoded stream accepts bytes"); return
      }
      safelyPump()
    }
  }
  func writePackets(_ packets: [Data]?, result incoming: @escaping FlutterResult) {
    guard rawFormat != nil, let packets = packets,
      !packets.contains(where: { $0.isEmpty || (kind == "aacPackets" && $0.count > 1 && $0[0] == 255 && $0[1] & 240 == 240) }) else {
      incoming(FlutterError(code: "invalidInput", message: "Expected complete nonempty codec packets", details: nil)); return
    }
    guard packets.count <= maxPackets, !packets.contains(where: { $0.count > (kind == "opusPackets" ? 65536 : 8192) }), packets.reduce(0, { $0 + $1.count }) <= maxWrite else {
      incoming(FlutterError(code: "inputTooLarge", message: "Packet batch exceeds limits", details: nil)); return
    }
    guard !writeBusy else { incoming(FlutterError(code: "busy", message: "Write pending", details: nil)); return }
    writeBusy = true
    let result: FlutterResult = { value in self.writeBusy = false; incoming(value) }
    queue.async { [self] in
      if closed || ended { reply(result, code: "inputClosed", message: "Stream ended"); return }
      pendingPackets = (packets, result); admit(); safelyPump()
    }
  }
  private func reply(_ result: @escaping FlutterResult, code: String? = nil, message: String? = nil) {
    DispatchQueue.main.async { result(code.map { FlutterError(code: $0, message: message, details: nil) }) }
  }
  private func admit() {
    if let (batch, result) = pendingPackets {
      while offset < batch.count && packets.offer(batch[offset], budget: capacity - (packet?.bytes.count ?? 0)) { offset += 1 }
      if offset == batch.count { pendingPackets = nil; offset = 0; reply(result) }
    }
    guard let (bytes, result) = pending else { return }
    if kind == "oggOpus" {
      let accepted = bytes.withUnsafeBytes { buffer in
        sa_ogg_feed(oggDecoder, buffer.bindMemory(to: UInt8.self).baseAddress?.advanced(by: offset), Int32(bytes.count - offset))
      }
      if accepted < 0 { fail(oggError(accepted), "Ogg input rejected"); return }
      offset += Int(accepted)
    } else {
      offset += parser.append(bytes, offset: offset, limit: parser.capacity - parser.size - (packet?.bytes.count ?? 0))
    }
    if offset == bytes.count { pending = nil; offset = 0; reply(result) }
  }
  private func safelyPump() {
    if closed { return }
    do {
      try pump()
      if !closed && progress.stalled(now: Int64(ProcessInfo.processInfo.systemUptime * 1000), position: decodedFrames,
        eof: ended && !eofForwarded, paused: paused || transferring) {
        fail("decoderStalled", "No decoder progress for 10 seconds after EOF")
      }
    }
    catch let e as StreamFailure { fail(e.code, e.message) }
    catch { fail("malformedInput", "Decoder failure: \(error)") }
  }
  private func pump() throws {
    if closed || transferring { return }
    if kind == "oggOpus" { try pumpOgg(); return }
    if decoderEnded {
      if !eofForwarded { eofForwarded = true; DispatchQueue.main.async { [self] in pcm?.call("endInput", bytes: nil, result: completion {}) } }
      return
    }
    if packet == nil {
      if let f = rawFormat { packet = packets.poll().map { EncodedPacket(bytes: $0, format: f) } }
      else { packet = try parser.next(eof: ended && pending == nil) }
      admit()
    }
    if rawFormat != nil && !pcmOpening && packet == nil {
      if ended && pendingPackets == nil && packets.bytes == 0 { snapshot("completed"); shutdown() }
      return
    }
    guard let f = rawFormat ?? parser.format else {
      if ended && parser.size == 0 && pending == nil { snapshot("completed"); shutdown() }
      return
    }
    if !pcmOpening { try setup(f); return }
    guard pcmReady else { return }
    if kind == "opusPackets" {
      if let packet = packet {
        let frames = packet.bytes.withUnsafeBytes { bytes in
          opusSamples.withUnsafeMutableBufferPointer { samples in
            sa_opus_decode(opusDecoder, bytes.bindMemory(to: UInt8.self).baseAddress, Int32(packet.bytes.count), samples.baseAddress)
          }
        }
        guard frames > 0 else { throw StreamFailure(code: "malformedInput", message: "Invalid Opus packet") }
        self.packet = nil
        let data = opusSamples.withUnsafeBytes { Data($0.prefix(Int(frames) * f.channels * 2)) }
        transfer(data, frames: Int(frames))
      } else if ended && pendingPackets == nil && packets.bytes == 0 && !eofForwarded {
        eofForwarded = true
        DispatchQueue.main.async { [self] in pcm?.call("endInput", bytes: nil, result: completion {}) }
      }
      return
    }
    guard let converter = converter, let inputFormat = inputFormat, let outputFormat = outputFormat else { return }
    // A temporarily empty network queue is not decoder EOF.
    if packet == nil && !ended { return }
    let compressed: AVAudioCompressedBuffer?
    if let packet = packet {
      let buffer = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1, maximumPacketSize: packet.bytes.count)
      packet.bytes.withUnsafeBytes { if let base = $0.baseAddress { buffer.data.copyMemory(from: base, byteCount: packet.bytes.count) } }
      buffer.byteLength = UInt32(packet.bytes.count); buffer.packetCount = 1
      buffer.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: UInt32(f.samples), mDataByteSize: UInt32(packet.bytes.count))
      compressed = buffer
    } else { compressed = nil }
    guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096) else { throw StreamFailure(code: "nativeFailure", message: "PCM allocation failed") }
    var supplied = false
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, inputStatus in
      if let compressed = compressed, !supplied { supplied = true; inputStatus.pointee = .haveData; return compressed }
      inputStatus.pointee = compressed == nil ? .endOfStream : .noDataNow
      return nil
    }
    if supplied { packet = nil }
    if status == .error { throw StreamFailure(code: "malformedInput", message: "Audio converter: \(String(describing: error))") }
    if status == .endOfStream { decoderEnded = true }
    if output.frameLength > 0 {
      guard let samples = output.int16ChannelData else { throw StreamFailure(code: "nativeFailure", message: "Missing PCM samples") }
      let data = Data(bytes: samples[0], count: Int(output.frameLength) * f.channels * 2)
      transfer(data, frames: Int(output.frameLength))
    }
  }
  private func oggError(_ status: Int32) -> String {
    switch status {
    case -3: return "unsupportedFormat"
    case -4: return "inputTooLarge"
    case -5: return "cancelled"
    case -6: return "nativeFailure"
    default: return "malformedInput"
    }
  }
  private func pumpOgg() throws {
    admit()
    if closed { return }
    if ended && pending == nil && !oggEnded { oggEnded = true; sa_ogg_end(oggDecoder) }
    if let (data, format) = oggPending {
      if !pcmOpening { try setup(format); return }
      if !pcmReady { return }
      oggPending = nil
      transfer(data, frames: data.count / (format.channels * 2))
      return
    }
    if eofForwarded { return }
    var channels: Int32 = 0
    let frames = oggSamples.withUnsafeMutableBufferPointer { sa_ogg_poll(oggDecoder, $0.baseAddress, &channels) }
    if frames > 0 {
      let data = oggSamples.withUnsafeBytes { Data($0.prefix(Int(frames * channels * 2))) }
      oggPending = (data, EncodedFormat(rate: 48000, channels: Int(channels), samples: 0))
    } else if frames == -1 {
      if !pcmOpening { snapshot("completed"); shutdown() }
      else { eofForwarded = true; DispatchQueue.main.async { [self] in pcm?.call("endInput", bytes: nil, result: completion {}) } }
    } else if frames < 0 { throw StreamFailure(code: oggError(frames), message: "Invalid or unsupported Ogg Opus stream") }
  }
  private func transfer(_ data: Data, frames: Int) {
    decodedFrames += Int64(frames)
    for byte in data { hash = (hash ^ UInt32(byte)) &* 16777619 }
    for i in stride(from: 0, to: data.count, by: 2) {
      let sample = Int16(bitPattern: UInt16(data[i]) | UInt16(data[i + 1]) << 8)
      peak = max(peak, abs(Int(sample)))
    }
    let stats: [String: Any] = ["decodedFrames": decodedFrames, "pcmHash": Int64(hash), "pcmPeak": peak]
    transferring = true
    DispatchQueue.main.async { [self] in diagnostics = stats; pcm?.call("write", bytes: data, result: completion { self.transferring = false; self.safelyPump() }) }
  }
  private func setup(_ f: EncodedFormat) throws {
    pcmOpening = true
    if kind == "opusPackets" {
      opusDecoder = sa_opus_create(Int32(f.channels))
      guard opusDecoder != nil else { throw StreamFailure(code: "nativeFailure", message: "Cannot create Opus decoder") }
      opusSamples = [Int16](repeating: 0, count: 5760 * f.channels)
    } else if kind != "oggOpus" {
      var description = parser.description ?? AudioStreamBasicDescription(mSampleRate: Double(f.rate), mFormatID: kind == "mp3" ? kAudioFormatMPEGLayer3 : kAudioFormatMPEG4AAC,
        mFormatFlags: kind == "mp3" ? 0 : 2, mBytesPerPacket: 0, mFramesPerPacket: UInt32(f.samples), mBytesPerFrame: 0,
        mChannelsPerFrame: UInt32(f.channels), mBitsPerChannel: 0, mReserved: 0)
      guard let input = AVAudioFormat(streamDescription: &description),
        let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(f.rate), channels: AVAudioChannelCount(f.channels), interleaved: true),
        let converter = AVAudioConverter(from: input, to: output) else { throw StreamFailure(code: "unsupportedFormat", message: "Decoder unavailable") }
      inputFormat = input; outputFormat = output; self.converter = converter
      converter.primeMethod = .none
      if let cookie = parser.cookie {
        converter.magicCookie = cookie
      } else if kind == "aacPackets" {
        let asc = (2 << 11) | (f.aacIndex << 7) | (f.channels << 3)
        converter.magicCookie = Data([UInt8(asc >> 8), UInt8(asc & 255)])
      }
    }
    var limits = config["buffers"] as! [String: Any]
    limits["maxWriteBytes"] = 65536; limits["inputCapacityBytes"] = 65536
    let pcmConfig: [String: Any] = ["input": ["kind": "pcm", "sampleRate": f.rate, "channels": f.channels, "sampleFormat": "s16le", "layout": "interleaved"], "buffers": limits, "startPaused": true, "boundedDecodedInput": true]
    if let error = PcmOutput.validate(pcmConfig) { throw StreamFailure(code: error, message: "Output capacity cannot hold this format") }
    DispatchQueue.main.async { [self] in
      let pcm = PcmOutput(generation: generation, config: pcmConfig) { [weak self] data in
        guard let self = self else { return }
        self.forward(data.merging(self.diagnostics) { _, new in new })
        if let state = data["state"] as? String, ["completed", "failed"].contains(state) { self.queue.async { self.shutdown() } }
      }
      self.pcm = pcm
      pcm.open(completion {
        self.pcmReady = true
        let method = self.paused ? "pause" : "resume"
        DispatchQueue.main.async { pcm.call(method, bytes: nil, result: self.completion { self.safelyPump() }) }
      })
    }
  }
  private func completion(_ success: @escaping () -> Void) -> FlutterResult {
    { value in self.queue.async {
      guard !self.closed else { return }
      if let error = value as? FlutterError { self.fail(error.code, error.message ?? error.code) }
      else { success() }
    } }
  }
  private func snapshot(_ state: String, code: String? = nil, message: String? = nil) {
    var data: [String: Any] = ["type": "snapshot", "generation": generation, "state": state, "positionUs": Int64(0), "bufferedUs": Int64(0)]
    if let code = code { data["errorCode"] = code; data["errorMessage"] = message ?? code }
    DispatchQueue.main.async { self.forward(data) }
  }
  private func forward(_ data: [String: Any]) {
    if terminalSent { return }
    if let state = data["state"] as? String, ["completed", "failed", "stopped"].contains(state) { terminalSent = true }
    event(data)
  }
  private func fail(_ code: String, _ message: String) { if closed { return }; snapshot("failed", code: code, message: message); shutdown() }
  private func shutdown() {
    guard !closed else { return }; closed = true
    sa_ogg_destroy(oggDecoder); oggDecoder = nil; oggPending = nil; oggSamples.removeAll()
    sa_opus_destroy(opusDecoder); opusDecoder = nil; opusSamples.removeAll()
    timer?.cancel(); timer = nil; converter = nil; packet = nil; parser.clear()
    if let (_, result) = pending { reply(result, code: "cancelled", message: "Stream stopped") }; pending = nil
    if let (_, result) = pendingPackets { reply(result, code: "cancelled", message: "Stream stopped") }; pendingPackets = nil; packets.clear()
    DispatchQueue.main.async { self.closePCM(nil) }
  }
  private func closePCM(_ done: (() -> Void)?) {
    if let done = done { closeWaiters.append(done) }
    if pcmClosing { return }
    guard let output = pcm else { let waiters = closeWaiters; closeWaiters.removeAll(); waiters.forEach { $0() }; return }
    pcmClosing = true
    output.close { [self] in
      pcm = nil; pcmClosing = false
      let waiters = closeWaiters; closeWaiters.removeAll(); waiters.forEach { $0() }
    }
  }
  func close(_ done: (() -> Void)?) { queue.async { self.shutdown(); DispatchQueue.main.async { self.closePCM(done) } } }
}
