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
    let writer = OutputGuard()
    for (now, position, paused, expected) in [
      (0, 0, false, false), (30000, 0, false, false), (39000, 0, true, false),
      (60000, 0, false, false), (69999, 1, false, false), (79998, 1, false, false),
      (79999, 1, false, true)
    ] {
      precondition(writer.stalled(now: Int64(now), position: Int64(position), eof: false,
                                  paused: paused, blocked: now > 0) == expected)
    }
    let zero = OutputGuard()
    precondition(!zero.stalled(now: 0, position: 0, eof: true, paused: false))
    precondition(!zero.stalled(now: 9999, position: 0, eof: true, paused: false))
    precondition(zero.stalled(now: 10000, position: 0, eof: true, paused: false))
    print("Output stall timing, pauses and underflow checks passed")
  }
}
