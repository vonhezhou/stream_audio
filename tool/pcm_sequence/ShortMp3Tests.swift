import Foundation

@main
enum ShortMp3Tests {
  static func main() {
    let header = Data(repeating: 1, count: 192)
    let payload = Data(repeating: 2, count: ShortMp3.inputLimit - header.count)
    let file = header + payload
    let raw = Data((0..<2304).map { UInt8(truncatingIfNeeded: $0) })
    func evidence(_ offset: Int64, valid: Int64 = 376) -> [String: Any] {
      ["leading": UInt32(0), "trailing": UInt32(0), "offset": offset,
       "bytes": Int64(payload.count), "count": Int64(1),
       "table": ["leading": Int32(90), "trailing": Int32(110), "valid": valid] as [String: Any]]
    }
    func run(_ packets: [Data], _ first: [String: Any], _ end: [String: Any]) -> Data {
      let stage = ShortMp3(file: file)
      let pcm = packets.count == 2 ? raw : raw.suffix(1152)
      precondition(stage.push(pcm, rate: 24000, channels: 1).isEmpty)
      let result = stage.finish(packets: packets, observations: ["first": first, "end": end])!
      precondition(stage.finish(packets: packets, observations: [:]) == nil)
      precondition(stage.push(raw, rate: 24000, channels: 1).isEmpty)
      return result
    }
    let both = [header, payload]
    let info = evidence(0)
    precondition(run(both, info, info) == raw[1332..<2084])
    precondition(run([payload], evidence(192), evidence(192)) == raw[1332..<2084])
    precondition(run(both, [:], [:]) == raw)
    precondition(run(both, evidence(192), info) == raw)
    precondition(run([header, payload.dropLast()], info, info) == raw)
    let invalid = evidence(0, valid: Int64.max)
    precondition(run(both, invalid, invalid) == raw)
    for input in [nil, file + Data([0])] {
      let stage = ShortMp3(file: input)
      precondition(stage.push(raw, rate: 24000, channels: 1) == [raw] && stage.peak == 0)
    }
    let changed = ShortMp3(file: file)
    precondition(changed.push(header, rate: 24000, channels: 1).isEmpty)
    precondition(changed.push(raw, rate: 48000, channels: 2) == [header, raw])
    precondition(changed.finish(packets: both, observations: [:]) == nil)
    let full = Data(repeating: 5, count: ShortMp3.pcmLimit)
    for cancel in [true, false] {
      let stage = ShortMp3(file: file)
      precondition(stage.push(full, rate: 24000, channels: 1).isEmpty)
      if cancel {
        stage.cancel()
        precondition(stage.push(raw, rate: 24000, channels: 1).isEmpty)
      } else {
        precondition(stage.push(raw, rate: 24000, channels: 1) == [full, raw])
        precondition(stage.push(raw, rate: 24000, channels: 1) == [raw])
      }
      precondition(stage.finish(packets: both, observations: [:]) == nil)
      precondition(stage.peak == ShortMp3.pcmLimit)
    }
    let queue = ReplayQueue()
    for size in [10, 20, 30] { queue.arrive(bytes: size) }
    precondition(queue.take() == 0 && queue.take() == nil)
    queue.mark(frames: 1920)
    precondition(queue.take() == 1)
    queue.mark(frames: 3840)
    queue.advance(79999)
    precondition(queue.take() == nil && queue.take() == nil && queue.waits == 1)
    queue.advance(80000)
    precondition(queue.take() == 2 && queue.maxBytes == 60 && queue.maxWaiting == 3)
    queue.advance(240000)
    queue.mark(frames: 5760)
    precondition(queue.drained && queue.marked == 3)
    let backlog = EncodedBacklog(limit: 6)
    var replies = [EncodedBacklog.Admission]()
    func offer(_ n: Int) {
      backlog.offer(size: n, load: { Data(repeating: UInt8(n), count: n) }) { replies.append($0) }
    }
    offer(7)
    offer(2)
    offer(4)
    offer(5)
    precondition(replies == [.tooLarge, .admitted, .admitted] && backlog.reads == 2)
    precondition(backlog.head == Data([2, 2]) && backlog.peak == 6)
    backlog.release()
    precondition(backlog.blocked && backlog.bytes == 4 && backlog.reads == 2)
    backlog.release()
    precondition(!backlog.blocked && backlog.head.count == 5 && backlog.resumes == 1)
    offer(1)
    offer(2)
    backlog.cancel()
    backlog.cancel()
    backlog.release()
    offer(1)
    precondition(replies == [.tooLarge, .admitted, .admitted, .admitted, .admitted, .cancelled, .cancelled])
    precondition(backlog.bytes == 0 && backlog.count == 0 && !backlog.blocked && backlog.reads == 4)
    print("PASS short MP3 staging, boundary admission and encoded backpressure")
  }
}
