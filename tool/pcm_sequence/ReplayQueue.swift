import Foundation

// 仅存放已到达文件的索引和字节计数。解码、写入、标记共用一个在途名额。
final class ReplayQueue {
  private var arrivals = [Int]()
  private var boundaries = [Int64]()
  private var cursor: Int64 = 0
  private var waitingBytes = 0
  private var busy = false
  private(set) var started = 0
  private(set) var maxWaiting = 0
  private(set) var maxBytes = 0
  private(set) var waits = 0
  private var lastBlocked = -1
  private(set) var marked = 0
  private var lastFrame = 0

  func arrive(bytes: Int) {
    arrivals.append(bytes)
    waitingBytes += bytes
    maxWaiting = max(maxWaiting, arrivals.count - started)
    maxBytes = max(maxBytes, waitingBytes)
  }

  func take() -> Int? {
    guard !busy, started < arrivals.count else { return nil }
    guard boundaries.count < 2 else {
      if lastBlocked != started { waits += 1; lastBlocked = started }
      return nil
    }
    busy = true
    waitingBytes -= arrivals[started]
    defer { started += 1 }
    return started
  }

  func mark(frames: Int) {
    precondition(busy && frames > lastFrame && boundaries.count < 2)
    lastFrame = frames
    marked += 1
    busy = false
    // 与原生 positionUs 一样向下取整，允许进度通知先于标记确认。
    let end = Int64(frames) * 1000000 / 24000
    if end > cursor { boundaries.append(end) }
  }

  func advance(_ us: Int64) {
    cursor = max(cursor, us)
    boundaries.removeAll { $0 <= cursor }
  }

  func cancel() {
    arrivals.removeAll()
    boundaries.removeAll()
    started = 0
    waitingBytes = 0
    busy = false
  }

  var drained: Bool { !busy && started == arrivals.count && boundaries.isEmpty }
}

// 完整文件的长度由上游先提供。只允许一个等待者，获准前不读取载荷。
// 队首包含正在解码或等待输出确认的文件，直到 markPcm 成功才归还额度。
final class EncodedBacklog {
  enum Admission { case admitted, tooLarge, cancelled }
  let limit: Int
  private var pending: (size: Int, resume: (Bool) -> Void)?
  private var files = [Data]()
  private(set) var cancelled = false
  private(set) var bytes = 0
  private(set) var peak = 0
  private(set) var pauses = 0
  private(set) var resumes = 0
  private(set) var reads = 0
  var blocked: Bool { pending != nil }
  var count: Int { files.count }
  var head: Data { files[0] }

  init(limit: Int) {
    precondition(limit > 0)
    self.limit = limit
  }

  func offer(size: Int, load: @escaping () -> Data, done: @escaping (Admission) -> Void) {
    guard !cancelled else { done(.cancelled); return }
    precondition(pending == nil)
    guard (1...limit).contains(size) else { done(.tooLarge); return }
    let accept = { [unowned self] (allowed: Bool) in
      guard allowed else { done(.cancelled); return }
      let data = load()
      precondition(data.count == size)
      files.append(data)
      reads += 1
      bytes += size
      peak = max(peak, bytes)
      done(.admitted)
    }
    if size <= limit - bytes {
      accept(true)
    } else {
      pauses += 1
      pending = (size, accept)
    }
  }

  func release() {
    guard !cancelled else { return }
    bytes -= files.removeFirst().count
    if let waiter = pending, waiter.size <= limit - bytes {
      pending = nil
      resumes += 1
      waiter.resume(true)
    }
  }

  func cancel() {
    cancelled = true
    files.removeAll()
    bytes = 0
    let waiter = pending
    pending = nil
    waiter?.resume(false)
  }
}
