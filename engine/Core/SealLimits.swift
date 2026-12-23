import Foundation

/// How strict Face ID is, chosen under Settings › Face › Security. Part of the root-owned seal: changing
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
    /// A head turn is asked only when something looks wrong: a screen or print outline, glare, or
    /// scans that just saw someone else. Without it such a scan goes on as if nothing was seen.
    var stepUp = true
    /// Administrator rights, sudo, keychain dialogs and the smart card always need the head turn: it shows the request is wanted,
    /// where a glance at the screen would also approve one another program made.
    var adminTurn = false
    /// The face must be towards the camera with the eyes open, as Face ID requires attention.
    var attention = true
    var blink = false, gaze = false
    var quickWindow = 0

    /// Kept by the app, sealed so that a program running as the user cannot switch them off:
    /// leave keychain and system password dialogs alone, leave Return to the user in filled dialogs, seconds a keychain dialog stays readable.
    var skipKeychain = false, skipSystem = false
    var confirmDialogs = false
    var keychainWait = 0

    static let key = "limits"
    static let idleRange = 3...60, failureRange = 0...20, pauseRange = 1...60, keychainRange = 0...10

    init() {}
    /// A seal without the entry (older versions) has the defaults; a malformed one is refused.
    init?(_ value: Any?) {
        guard let value else { return }
        guard let d = value as? [String: Int], let live = d["tokenLiveness"], (0...1).contains(live),
              let idle = d["tokenIdle"], Self.idleRange.contains(idle),
              let count = d["failures"], Self.failureRange.contains(count),
              let pause = d["pauseMinutes"], Self.pauseRange.contains(pause) else { return nil }
        // Newer entries: a seal written before them has their default.
        func flag(_ name: String, _ fallback: Bool) -> Bool? {
            guard let v = d[name] else { return fallback }
            return (0...1).contains(v) ? v == 1 : nil
        }
        guard let step = flag("stepUp", true), let look = flag("attention", true),
              let blinkFlag = flag("blink", false), let gazeFlag = flag("gaze", false),
              let admin = flag("adminTurn", false), let confirm = flag("confirmDialogs", false),
              let noKeychain = flag("skipKeychain", false), let noSystem = flag("skipSystem", false),
              case let quick = d["quickWindow"] ?? 0, (0...10).contains(quick),
              case let wait = d["keychainWait"] ?? 0, Self.keychainRange.contains(wait) else { return nil }
        (tokenLiveness, tokenIdle, failures, pauseMinutes) = (live == 1, idle, count, pause)
        quickWindow = quick
        (blink, gaze) = (blinkFlag, gazeFlag)
        (stepUp, attention, adminTurn) = (step, look, admin)
        (confirmDialogs, keychainWait) = (confirm, wait)
        (skipKeychain, skipSystem) = (noKeychain, noSystem)
    }
    var dictionary: [String: Int] {
        var values = ["tokenLiveness": tokenLiveness ? 1 : 0, "tokenIdle": tokenIdle, "failures": failures,
         "pauseMinutes": pauseMinutes, "stepUp": stepUp ? 1 : 0, "attention": attention ? 1 : 0,
         "adminTurn": adminTurn ? 1 : 0, "skipKeychain": skipKeychain ? 1 : 0, "skipSystem": skipSystem ? 1 : 0,
         "confirmDialogs": confirmDialogs ? 1 : 0, "keychainWait": keychainWait]
        // Preserve canonical legacy profile dictionaries when both options are off.
        if quickWindow > 0 { values["quickWindow"] = quickWindow }
        if blink { values["blink"] = 1 }
        if gaze { values["gaze"] = 1 }
        return values
    }
}
