import Foundation
import AVFoundation
import FlutterMacOS

// 离线测试入口。与 AudioSequence 相同的解码和逐块确认路径，仅播放验证模式启动输出。
@main
final class ExportMp3 {
  let files: [String]
  let writes: [Int]
  let detailed: Bool
  let metadata: Bool
  let short: Bool
  let play: Bool
  let cancelFirst: Bool
  enum Series: String { case normal = "--series", delayed = "--hold-eof", cancel = "--cancel-delivery" }
  let series: Series?
  let offsets: [Int]
  let backlog: EncodedBacklog?
  let cancelBacklog: Bool
  var outputBlocked = false
  var cancelledOffers = 0
  let replay = ReplayQueue()
  var peakStage = 0
  var contentPeak = 0
  var maxLag = 0.0
  var timeline: Bool { !offsets.isEmpty }
  var capture = Capture()
  var cancelledWrites = 0
  var marks = 0
  var started = 0.0
  var firstRaw = 0.0
  var eof = 0.0
  var now: Double { ProcessInfo.processInfo.systemUptime * 1000 }
  var output: PcmOutput?
  var reference = [Int16]()
  var split = 0

  init() {
    var args = CommandLine.arguments.dropFirst()
    metadata = args.first == "--metadata"
    series = Series(rawValue: args.first ?? "")
    cancelBacklog = args.first == "--cancel-backlog"
    if cancelBacklog || args.first == "--bounded" {
      backlog = EncodedBacklog(limit: ShortMp3.inputLimit)
      args = args.dropFirst()
      precondition(args.first?.hasPrefix("--timeline=") == true)
    } else {
      backlog = nil
    }
    let timing = "--timeline="
    if let flag = args.first, flag.hasPrefix(timing) {
      offsets = flag.dropFirst(timing.count).split(separator: ",").map { Int($0)! }
      precondition(offsets.first == 0 && offsets == offsets.sorted() && offsets.count == args.count - 1)
    } else {
      offsets = []
    }
    play = args.first == "--play-pair" || series != nil || !offsets.isEmpty
    cancelFirst = args.first == "--cancel-first"
    short = play || cancelFirst || args.first == "--short"
    if metadata || short { args = args.dropFirst() }
    let prefix = "--writes="
    detailed = args.first?.hasPrefix(prefix) == true
    if detailed {
      let sizes = args.removeFirst().dropFirst(prefix.count).split(separator: ",")
      writes = sizes.map { Int($0) ?? 0 }
      precondition(!writes.isEmpty && writes.allSatisfy { (1...65536).contains($0) })
    } else {
      writes = [65536]
    }
    files = Array(args)
  }
  var decoder: CompressedOutput!
  var pcm = Data()
  var index = 0

  // 属性不可用时保留 OSStatus，不能当作前后各有零帧。
  static func packetTable(_ read: (inout UInt32, inout AudioFilePacketTableInfo) -> OSStatus) -> [String: Any] {
    var table = AudioFilePacketTableInfo()
    var size = UInt32(MemoryLayout.size(ofValue: table))
    let status = read(&size, &table)
    guard status == noErr, size == MemoryLayout.size(ofValue: table) else {
      return ["status": status, "size": size]
    }
    return ["valid": table.mNumberValidFrames, "leading": table.mPrimingFrames,
            "trailing": table.mRemainderFrames]
  }

  static func observe(_ stream: AudioFileStreamID?, _ converter: AVAudioConverter) -> [String: Any] {
    let prime = converter.primeInfo
    var fields: [String: Any] = ["leading": prime.leadingFrames, "trailing": prime.trailingFrames]
    if let stream {
      for (key, property) in [("offset", kAudioFileStreamProperty_DataOffset),
                              ("bytes", kAudioFileStreamProperty_AudioDataByteCount),
                              ("count", kAudioFileStreamProperty_AudioDataPacketCount)] {
        var value: Int64 = 0
        var size: UInt32 = 8
        if AudioFileStreamGetProperty(stream, property, &size, &value) == noErr && size == 8 {
          fields[key] = value
        }
      }
      fields["table"] = packetTable { size, table in
        AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_PacketTableInfo, &size, &table)
      }
    }
    return fields
  }

  static func fileTable(_ url: URL) -> [String: Any] {
    var file: AudioFileID?
    let status = AudioFileOpenURL(url as CFURL, .readPermission, kAudioFileMP3Type, &file)
    guard status == noErr, let file else { return ["openStatus": status] }
    defer { AudioFileClose(file) }
    var fields = packetTable { size, table in
      AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &size, &table)
    }
    for (key, property) in [("offset", kAudioFilePropertyDataOffset),
                            ("bytes", kAudioFilePropertyAudioDataByteCount),
                            ("count", kAudioFilePropertyAudioDataPacketCount)] {
      var value: Int64 = 0
      var size: UInt32 = 8
      if AudioFileGetProperty(file, property, &size, &value) == noErr && size == 8 {
        fields[key] = value
      }
    }
    return fields
  }

  static func main() {
    let probe = ExportMp3()
    precondition(!probe.files.isEmpty, "Expected MP3 input paths")
    if probe.cancelFirst { precondition(probe.files.count == 2) }
    if probe.play {
      if !probe.timeline {
        precondition(probe.series == nil ? probe.files.count == 2 : (4...16).contains(probe.files.count))
      }
      probe.openOutput()
      // 回放预算覆盖最后一次到达、每段最多 32 KiB 的 PCM 及既有排空余量。
      let budget = probe.timeline ? (probe.offsets.last! / 1000 + probe.files.count * 32768 / 48000 + 10) : 10
      DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(budget)) { fatalError("Playback timed out") }
    } else {
      probe.next()
    }
    dispatchMain()
  }

  func check(_ error: Any?) {
    if let error { fatalError("\(files[index]): \(error)") }
  }

  let limits = ["inputCapacityBytes": 262144, "decodedCapacityUs": 500000,
      "startupWatermarkUs": 60000, "resumeWatermarkUs": 120000, "maxWriteBytes": 65536,
      "maxPacketsPerWrite": 64]

  func cancelIfBlocked() {
    guard cancelBacklog, outputBlocked, let backlog, backlog.blocked, let output else { return }
    let reads = backlog.reads
    precondition(reads > 1 && reads < files.count && backlog.count == reads)
    backlog.cancel()
    replay.cancel()
    decoder = nil
    output.close { [self] in
      precondition(cancelledWrites == 1 && cancelledOffers == 1 && marks == 0)
      precondition(backlog.reads == reads && !backlog.blocked && replay.drained)
      precondition(backlog.count == 0 && backlog.bytes == 0)
      print("PASS cancel reads=\(reads) peak=\(backlog.peak) remaining=\(backlog.bytes)")
      exit(0)
    }
  }

  func pumpReplay() {
    guard backlog?.cancelled != true, let ready = replay.take() else { return }
    precondition(ready == index)
    next()
  }

  func scheduleReplay() {
    let sizes = files.map { (try! FileManager.default.attributesOfItem(atPath: $0)[.size] as! NSNumber).intValue }
    let origin = DispatchTime.now()
    let start = now
    func enqueue(_ i: Int) {
      guard i < offsets.count else { return }
      let ms = offsets[i]
      DispatchQueue.main.asyncAfter(deadline: origin + .milliseconds(ms)) { [self] in
        maxLag = max(maxLag, now - start - Double(ms))
        let admitted = { [self] in
          replay.arrive(bytes: sizes[i])
          enqueue(i + 1)
          pumpReplay()
        }
        guard let backlog else { admitted(); return }
        backlog.offer(size: sizes[i], load: { [self] in
          try! Data(contentsOf: URL(fileURLWithPath: files[i]))
        }) { [self] result in
          switch result {
          case .admitted: admitted()
          case .cancelled: cancelledOffers += 1
          case .tooLarge: fatalError("Oversized fixture for bounded probe")
          }
        }
        cancelIfBlocked()
      }
    }
    enqueue(0)
  }

  func openOutput() {
    var buffers = limits
    if series != nil || timeline { buffers["decodedCapacityUs"] = 200000 }
    let config: [String: Any] = ["input": ["sampleRate": 24000, "channels": 1],
                                 "buffers": buffers, "startPaused": series != nil || cancelBacklog]
    let player = PcmOutput(generation: Int64(index + 1), config: config) { [self] event in
      if event["state"] as? String == "failed" { fatalError("\(event)") }
      if timeline, let us = event["positionUs"] as? Int64 {
        replay.advance(us)
        pumpReplay()
      }
      if event["state"] as? String == "completed" {
        precondition(marks == files.count - cancelledWrites)
        precondition(cancelledWrites == (series == .cancel ? 1 : 0))
        if timeline, let output {
          precondition(replay.drained && replay.marked == marks)
          var stats: [String: Any] = [
            "marks": marks, "frames": reference.count, "maxArrivalLagMs": maxLag,
            "waitingFiles": replay.maxWaiting, "waitingBytes": replay.maxBytes,
            "boundaryWaits": replay.waits, "boundaries": output.peakBoundaries,
            "stageBytes": peakStage, "bufferedFrames": contentPeak]
          if let backlog {
            precondition(backlog.reads == files.count && backlog.count == 0 && backlog.bytes == 0)
            precondition(!backlog.blocked && backlog.pauses == backlog.resumes)
            stats["encodedPeak"] = backlog.peak
            stats["reads"] = backlog.reads
            stats["pauses"] = backlog.pauses
            stats["resumes"] = backlog.resumes
          }
          print(String(decoding: try! JSONSerialization.data(withJSONObject: stats), as: UTF8.self))
        }
        capture.check(reference, split: split, entire: series != nil || timeline)
        exit(0)
      }
    }
    output = player
    player.open { [self] error in
      check(error)
      player.probeTap(capture)
      if timeline { scheduleReplay() } else { next() }
    }
  }

  // 测试接收端单独保存参考波形。超限时先确认暂存块，再交付当前块。
  func deliver(_ blocks: ArraySlice<Data>, then done: @escaping () -> Void) {
    guard let data = blocks.first else { done(); return }
    if let output {
      data.withUnsafeBytes { reference.append(contentsOf: $0.bindMemory(to: Int16.self)) }
      let cancel = cancelBacklog || (series == .cancel && index == 0)
      let submitted = now
      if series != nil { precondition(firstRaw >= started && eof >= started && submitted >= eof) }
      output.call("writeDecoded", bytes: data) { [self] error in
        if cancel {
          precondition((error as? FlutterError)?.code == "cancelled" && cancelledWrites == 0)
          cancelledWrites += 1
          return
        }
        check(error)
        if series != nil {
          print("file=\(index) rawMs=\(firstRaw-started) eofMs=\(eof-started) submitMs=\(submitted-started) ackWaitMs=\(now-submitted)")
        }
        deliver(blocks.dropFirst(), then: done)
      }
      if cancelBacklog {
        output.probeBlocked { [self] in
          outputBlocked = true
          cancelIfBlocked()
        }
      } else if series != nil && marks == 0 {
        output.probeBlocked { [self] in
          precondition(marks == 0)
          if cancel {
            output.close { [self] in
              precondition(cancelledWrites == 1 && marks == 0)
              print("PASS cancelled pending write after 4800 frames admitted")
              reference.removeAll()
              capture = Capture()
              index += 1
              openOutput()
            }
          } else {
            output.call("resume", bytes: nil, result: check)
          }
        }
      }
    } else {
      pcm.append(data)
      deliver(blocks.dropFirst(), then: done)
    }
  }

  func complete(_ stage: ShortMp3, _ file: URL) {
    if let output {
      output.call("markPcm", bytes: nil) { [self] error in
        check(error)
        if timeline {
          peakStage = max(peakStage, stage.peak)
          replay.mark(frames: reference.count)
        }
        marks += 1
        if marks == 1 { split = reference.count }
        // 归还额度可能同步唤醒上游，先推进索引并解除旧解码器对输入的引用。
        let more = index + 1 < files.count
        if more { index += 1 }
        if let backlog {
          decoder = nil
          backlog.release()
        }
        if more {
          if timeline { pumpReplay() } else { next() }
        } else {
          if !timeline { precondition(split >= 6000 && reference.count >= split + 6000) }
          if timeline { contentPeak = output.peakBufferedFrames }
          // 节点 tap 按批交付。仅在末段之后补静音，让末批跨过验收窗口。
          print("marks=\(marks) frames=\(reference.count), split=\(split)")
          output.call("writeDecoded", bytes: Data(repeating: 0, count: 12000)) { [self] error in
            check(error)
            output.call("endInput", bytes: nil, result: check)
          }
        }
      }
    } else {
      let row: [String: Any] = ["name": file.lastPathComponent, "peak": stage.peak, "trimmed": stage.trimmed]
      print(String(decoding: try! JSONSerialization.data(withJSONObject: row), as: UTF8.self))
      try! pcm.write(to: file.appendingPathExtension("s16le"), options: .withoutOverwriting)
      index += 1
      next()
    }
  }

  func next() {
    if index == files.count { exit(0) }
    let file = URL(fileURLWithPath: files[index])
    let input = backlog?.head ?? (try! Data(contentsOf: file))
    let stage = short ? ShortMp3(file: input) : nil
    started = now
    firstRaw = 0
    eof = 0
    var offset: Int64 = 0
    var cancelled = false
    let config: [String: Any] = ["input": ["kind": "mp3"], "buffers": limits,
                                 "decodeOnly": true, "probeMetadata": metadata || stage?.collecting == true,
                                 "skipPacketTrace": stage?.collecting == false]
    pcm = Data()
    decoder = CompressedOutput(generation: Int64(index + 1), config: config) { [self] event in
      guard !cancelled else { return }
      if event["state"] as? String == "failed" { fatalError("\(file): \(event)") }
      if let length = event["length"] as? Int {
        if offset == 0 { firstRaw = now }
        let rate = event["rate"] as! Int
        let channels = event["channels"] as! Int
        if !short || play { precondition(rate == 24000 && channels == 1) }
        let data = decoder.readDecoded(offset, length)!
        offset += Int64(length)
        let blocks = stage?.push(data, rate: rate, channels: channels) ?? [data]
        if cancelFirst && index == 0, let stage {
          precondition(stage.peak > 0 && blocks.isEmpty && pcm.isEmpty)
          cancelled = true
          stage.cancel()
          decoder.close { [self] in
            precondition(pcm.isEmpty)
            index += 1
            next()
          }
          return
        }
        deliver(blocks[...]) { [self] in
          decoder.call("acceptDecoded", bytes: nil, result: check)
        }
      } else if event["state"] as? String == "completed" {
        let packets = decoder.suppliedPackets
        if let stage {
          let tail = stage.finish(packets: packets, observations: decoder.trimObservations)
          if play { precondition(stage.trimmed, "Expected eligible file") }
          deliver(tail.map { [$0] } ?? []) { [self] in complete(stage, file) }
          return
        }
        precondition(!pcm.isEmpty)
        guard let first = packets.first, let start = input.range(of: first)?.lowerBound else {
          fatalError("Cannot locate first native packet in \(file)")
        }
        if metadata {
          var report = decoder.trimObservations
          report["file"] = Self.fileTable(file)
          report["firstByte"] = start
          report["sizes"] = packets.map { $0.count }
          report["contiguous"] = packets.reduce(into: Data()) { $0.append($1) } == input[start...]
          report["packets"] = packets.count
          report["frames"] = pcm.count / 2
          report["name"] = file.lastPathComponent
          let data = try! JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
          print(String(decoding: data, as: UTF8.self))
        } else if detailed {
          let sizes = packets.map { String($0.count) }.joined(separator: ",")
          var cursor = start
          for packet in packets {
            precondition(input[cursor...].starts(with: packet), "Non-contiguous packets in \(file)")
            cursor += packet.count
          }
          print("\(index) \(start) \(sizes)")
        } else if input.count <= 65536 {
          print("\(index) \(start) \(packets.count)")
        }
        try! pcm.write(to: file.appendingPathExtension("s16le"), options: .withoutOverwriting)
        index += 1
        next()
      }
    }
    decoder.open { [self] error in
      check(error)
      write(input, 0, active: { !cancelled })
    }
  }

  func write(_ input: Data, _ start: Int, _ step: Int = 0, active: @escaping () -> Bool) {
    if start == input.count {
      let finish = { [self] in
        guard active() else { return }
        eof = now
        decoder.call("endInput", bytes: nil) { [self] error in
          if active() { check(error) }
        }
      }
      if series == .delayed {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(40), execute: finish)
      } else {
        finish()
      }
      return
    }
    let end = min(start + writes[step % writes.count], input.count)
    decoder.call("write", bytes: input.subdata(in: start..<end)) { [self] error in
      guard active() else { return }
      check(error)
      write(input, end, step + 1, active: active)
    }
  }
}
