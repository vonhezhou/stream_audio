import Foundation

/// Monotonic milliseconds. A network gap or intentional pause is never a stall.
final class OutputGuard {
  private var since: Int64?
  private var position: Int64 = 0
  func stalled(now: Int64, position: Int64, eof: Bool, paused: Bool, blocked: Bool = false) -> Bool {
    guard !paused && (eof || blocked) else {
      since = nil
      return false
    }
    if position != self.position || since == nil { since = now }
    self.position = position
    return now - since! >= 10000
  }
}
