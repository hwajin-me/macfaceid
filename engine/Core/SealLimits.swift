import Foundation

/// Fingertips held on the trackpad (Beta), around their centre, in tenths of a millimetre. How it is
/// read and compared: FingerShape.swift.
struct FingerShape: Equatable {
    static let counts = 4...5
    /// No trackpad is larger; closer fingertips are one contact seen twice.
    static let reach = 2000, separation = 80
    private let values: [Int]
    var points: [FingerPoint] {
        stride(from: 0, to: values.count, by: 2).map {
            FingerPoint(x: Double(values[$0]) / 10, y: Double(values[$0 + 1]) / 10)
        }
    }
    init?(_ placed: [FingerPoint]) {
        guard placed.allSatisfy({ abs($0.x) < 1000 && abs($0.y) < 1000 }) else { return nil }
        self.init(values: Self.centred(placed).flatMap { [Int(($0.x * 10).rounded()), Int(($0.y * 10).rounded())] })
    }
    private init?(values: [Int]) {
        guard values.count % 2 == 0, Self.counts.contains(values.count / 2),
              values.allSatisfy({ (-Self.reach...Self.reach).contains($0) }) else { return nil }
        self.values = values
        for i in stride(from: 0, to: values.count, by: 2) {
            for j in stride(from: i + 2, to: values.count, by: 2) {
                let x = values[i] - values[j], y = values[i + 1] - values[j + 1]
                if x * x + y * y < Self.separation * Self.separation { return nil }
            }
        }
    }
    static func centred(_ p: [FingerPoint]) -> [FingerPoint] {
        guard !p.isEmpty else { return [] }
        let n = Double(p.count)
        let x = p.reduce(0) { $0 + $1.x } / n, y = p.reduce(0) { $0 + $1.y } / n
        return p.map { FingerPoint(x: $0.x - x, y: $0.y - y) }
    }
    /// Flat integers, like the other limits: `fingers`, then `finger0` x, `finger1` y and so on.
    static func read(_ d: [String: Int]) -> FingerShape?? {
        let present = d.keys.filter { $0.hasPrefix("finger") }
        guard let count = d["fingers"] else { return present.isEmpty ? .some(nil) : nil }
        guard counts.contains(count), present.count == count * 2 + 1 else { return nil }
        let values = (0..<count * 2).compactMap { d["finger\($0)"] }
        guard values.count == count * 2, let shape = FingerShape(values: values) else { return nil }
        return .some(shape)
    }
    var dictionary: [String: Int] {
        var d = ["fingers": values.count / 2]
        for (i, v) in values.enumerated() { d["finger\(i)"] = v }
        return d
    }
}

/// Points joined with one finger (Beta), 0...8 from the top left. Read by DrawnPattern.swift.
struct DrawnPattern: Equatable {
    static let minimum = 5
    let nodes: [Int]
    init?(_ nodes: [Int]) {
        guard (Self.minimum...9).contains(nodes.count), nodes.allSatisfy({ (0...8).contains($0) }),
              // Only what a finger can draw: a jump over a free point takes it along.
              nodes.reduce(into: [Int](), { $0 = Self.adding($1, to: $0) }) == nodes else { return nil }
        self.nodes = nodes
    }
    static func adding(_ node: Int, to nodes: [Int]) -> [Int] {
        guard !nodes.contains(node) else { return nodes }
        guard let last = nodes.last else { return [node] }
        let x = last % 3 + node % 3, y = last / 3 + node / 3
        let middle = y / 2 * 3 + x / 2
        let jumps = x % 2 == 0 && y % 2 == 0 && !nodes.contains(middle)
        return nodes + (jumps ? [middle, node] : [node])
    }
    /// One number, a digit from 1 to 9 for each point.
    var code: Int { nodes.reduce(0) { $0 * 10 + $1 + 1 } }
    init?(code: Int) {
        guard code > 0, code <= 999_999_999 else { return nil }
        self.init(String(code).compactMap(\.wholeNumberValue).map { $0 - 1 })
    }
}

struct FingerPoint: Equatable {
    var x: Double, y: Double
}

/// Everything about patterns that stays on this Mac.
struct PatternChoice: Equatable {
    var shape: FingerShape?
    var path: DrawnPattern?
    var unlock = false
}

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
    /// Beta: this shape held on the trackpad also approves sudo and dialogs. Nil: off.
    var shape: FingerShape?
    /// Beta: the same for a drawn path. Either one is enough.
    var path: DrawnPattern?
    /// Both also unlock the Mac. Apart, because the lock screen is where a copied pattern costs most.
    var patternUnlock = false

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
              case let wait = d["keychainWait"] ?? 0, Self.keychainRange.contains(wait),
              let fingers = FingerShape.read(d) else { return nil }
        shape = fingers
        if let code = d["path"] {
            guard let drawn = DrawnPattern(code: code) else { return nil }
            path = drawn
        }
        guard let unlock = flag("patternUnlock", false) else { return nil }
        patternUnlock = unlock
        (tokenLiveness, tokenIdle, failures, pauseMinutes) = (live == 1, idle, count, pause)
        quickWindow = quick
        (blink, gaze) = (blinkFlag, gazeFlag)
        (stepUp, attention, adminTurn) = (step, look, admin)
        (confirmDialogs, keychainWait) = (confirm, wait)
        (skipKeychain, skipSystem) = (noKeychain, noSystem)
    }
    var patterns: PatternChoice {
        get { PatternChoice(shape: shape, path: path, unlock: patternUnlock) }
        set { (shape, path, patternUnlock) = (newValue.shape, newValue.path, newValue.unlock) }
    }
    /// For the preferences and copied profiles: patterns are only kept in the seal.
    var withoutShape: SealLimits {
        var copy = self
        copy.patterns = PatternChoice()
        return copy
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
        if let shape { values.merge(shape.dictionary) { $1 } }
        if let path { values["path"] = path.code }
        if patternUnlock { values["patternUnlock"] = 1 }
        return values
    }
}
