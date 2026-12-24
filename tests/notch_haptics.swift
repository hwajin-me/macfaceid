import AppKit

@main enum NotchHapticsTests {
    static func main() {
        let frame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let left = CGRect(x: 0, y: 950, width: 656, height: 32), right = CGRect(x: 856, y: 950, width: 656, height: 32)
        let notch = NotchHoverGate.notch(frame: frame, safeTop: 32, left: left, right: right)!
        precondition(notch == CGRect(x: 656, y: 950, width: 200, height: 32))
        precondition(NotchHoverGate.notch(frame: frame, safeTop: 0, left: left, right: right) == nil, "No camera housing")
        precondition(NotchHoverGate.notch(frame: frame, safeTop: 32, left: nil, right: right) == nil)
        precondition(NotchHoverGate.notch(frame: frame, safeTop: 32, left: right, right: left) == nil)

        let over = CGPoint(x: 750, y: 960), away = CGPoint(x: 750, y: 500)
        var gate = NotchHoverGate()
        func moved(_ point: CGPoint, _ now: TimeInterval) -> Bool { gate.moved(to: point, notches: [notch], now: now) }
        precondition(!moved(away, 0) && moved(over, 1) && !moved(over, 2), "One tap per entry")
        precondition(!moved(CGPoint(x: 750, y: 947), 3) && !moved(over, 4), "Jitter on the edge is not a new entry")
        precondition(!moved(away, 5) && moved(CGPoint(x: 750, y: 982), 6), "The top edge belongs to the notch")
        precondition(!moved(CGPoint(x: 750, y: 984), 7) && !moved(over, 7.5), "Jitter across the seam of a display above stays quiet")
        precondition(!moved(CGPoint(x: 750, y: 990), 7.6) && !moved(CGPoint(x: 750, y: 984), 7.7), "A display above is not the notch")
        precondition(moved(over, 8), "Coming down from it is an entry")
        precondition(!moved(away, 8.05) && !moved(over, 8.1), "Quick re-entry stays quiet")
        precondition(!moved(away, 9) && moved(over, 10), "A later entry taps again")
        gate.reset(over, notches: [notch])
        precondition(!moved(over, 20) && !moved(away, 21) && moved(over, 22), "A pointer already there must leave first")
        gate.reset(over, notches: [])
        precondition(!gate.moved(to: over, notches: [], now: 30), "No notch, no tap")

        var full = NotchHoverGate()
        func pointer(_ point: CGPoint, _ now: TimeInterval, dragging: Bool = false, active: Bool = true) -> Bool {
            full.pointer(at: point, notches: [notch], now: now, dragging: dragging, sessionIsActive: active)
        }
        precondition(!pointer(away, 0) && pointer(over, 1), "Normal entry")
        precondition(!pointer(away, 2) && !pointer(over, 3, dragging: true) && !pointer(over, 4), "Dropping on the notch is not an entry")
        precondition(!pointer(away, 5) && pointer(over, 6), "Hovering works again after a drag")
        precondition(!pointer(away, 7))
        full.suspended = true
        precondition(!pointer(over, 8, active: false) && full.suspended, "Locked: silent and still suspended")
        precondition(!pointer(over, 9) && !full.suspended && !pointer(over, 10), "Back with the pointer on the notch: no second tap")
        precondition(!pointer(away, 11) && pointer(over, 12), "The next entry after unlocking taps")
        precondition(!pointer(away, 13) && !pointer(over, 14, active: false), "Never taps in an inactive session")

        let console = kCGSessionOnConsoleKey as String
        precondition(NotchHaptics.isActive(session: [console: true]))
        precondition(!NotchHaptics.isActive(session: [console: true, "CGSSessionScreenIsLocked": true]), "Locked")
        precondition(!NotchHaptics.isActive(session: [console: false]) && !NotchHaptics.isActive(session: [:])
                     && !NotchHaptics.isActive(session: nil), "Switched out or unknown")

        let name = "mugshot.notch-haptics.test", defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        MainActor.assumeIsolated {
            precondition(NotchHaptics.enabled(defaults), "On by default")
            defaults.set(false, forKey: NotchHaptics.key)
            precondition(!NotchHaptics.enabled(defaults))
        }
        defaults.removePersistentDomain(forName: name)
        print("OK: notch hover haptics")
    }
}
