import Foundation
@main struct OutputGuardCheck {
  static func main() {
    let guardState = OutputGuard()
    for (now, position, eof, paused, expected) in [
      (0, 0, false, false, false), (60000, 0, false, false, false),
      (60001, 0, true, true, false), (120000, 0, true, true, false),
      (120001, 0, true, false, false), (129000, 1, true, false, false),
      (138999, 1, true, false, false), (139000, 1, true, false, true)
    ] {
      precondition(guardState.stalled(now: Int64(now), position: Int64(position), eof: eof, paused: paused) == expected)
    }
    let zero = OutputGuard()
    precondition(!zero.stalled(now: 0, position: 0, eof: true, paused: false))
    precondition(!zero.stalled(now: 9999, position: 0, eof: true, paused: false))
    precondition(zero.stalled(now: 10000, position: 0, eof: true, paused: false))
    print("Output stall timing, pauses and underflow checks passed")
  }
}
