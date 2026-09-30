import Foundation

/// Monotonic milliseconds. A network gap or intentional pause is never a stall.
final class OutputGuard {
  private var since: Int64?
  private var position: Int64 = 0
  func stalled(now: Int64, position: Int64, eof: Bool, paused: Bool) -> Bool {
    if !eof || paused || position != self.position || since == nil { since = now }
    self.position = position
    return eof && !paused && now - since! >= 10000
  }
}
