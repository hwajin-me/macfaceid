import Foundation

/// How strict Face ID is, chosen under Settings › Security. Part of the root-owned seal: changing
/// it takes an administrator, so a program running as the user cannot relax it. Shared by the
/// engine (reads), the installer (writes) and the app (shows).
struct SealLimits: Equatable {
    /// The smart card needs the lighting and head-turn check even when it is off elsewhere.
    var tokenLiveness = false
    /// Seconds since the keyboard or mouse was used for the smart card to answer.
    var tokenIdle = 10
    /// Scans in a row that saw someone else before Face ID pauses; 0 never pauses.
    var failures = 5
    var pauseMinutes = 2

    static let key = "limits"
    static let idleRange = 3...60, failureRange = 0...20, pauseRange = 1...60

    init() {}
    /// A seal without the entry (older versions) has the defaults; a malformed one is refused.
    init?(_ value: Any?) {
        guard let value else { return }
        guard let d = value as? [String: Int], let live = d["tokenLiveness"], (0...1).contains(live),
              let idle = d["tokenIdle"], Self.idleRange.contains(idle),
              let count = d["failures"], Self.failureRange.contains(count),
              let pause = d["pauseMinutes"], Self.pauseRange.contains(pause) else { return nil }
        (tokenLiveness, tokenIdle, failures, pauseMinutes) = (live == 1, idle, count, pause)
    }
    var dictionary: [String: Int] {
        ["tokenLiveness": tokenLiveness ? 1 : 0, "tokenIdle": tokenIdle, "failures": failures, "pauseMinutes": pauseMinutes]
    }
}
