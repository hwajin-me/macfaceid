import AppKit

// Hovering over the camera housing gives one trackpad tap per entry. Mouse events are only
// observed, never intercepted: menus, clicks and other notch apps keep working as before.
struct NotchHoverGate {
    static let leaveMargin: CGFloat = 4
    static let minimumInterval: TimeInterval = 0.25

    private(set) var inside = false
    var suspended = false   // locked, asleep or switched out
    private var lastTap: TimeInterval?

    // The pointer reaches the exact top edge (y == maxY), which CGRect.contains leaves out.
    static func contains(_ point: CGPoint, in rect: CGRect) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY
    }

    static func notch(frame: CGRect, safeTop: CGFloat, left: CGRect?, right: CGRect?) -> CGRect? {
        guard safeTop > 0, let left, let right, right.minX > left.maxX else { return nil }
        return CGRect(x: left.maxX, y: frame.maxY - safeTop, width: right.minX - left.maxX, height: safeTop)
    }

    // A pointer already over the notch must leave before it can tap.
    mutating func reset(_ point: CGPoint, notches: [CGRect]) {
        inside = notches.contains { Self.contains(point, in: $0) }
    }

    // True once per entry. Leaving takes a few extra points, so a pointer resting on the edge
    // does not buzz repeatedly.
    mutating func moved(to point: CGPoint, notches: [CGRect], now: TimeInterval) -> Bool {
        if inside {
            inside = notches.contains { Self.contains(point, in: $0.insetBy(dx: -Self.leaveMargin, dy: -Self.leaveMargin)) }
            return false
        }
        guard notches.contains(where: { Self.contains(point, in: $0) }) else { return false }
        inside = true
        if let lastTap, now - lastTap < Self.minimumInterval { return false }
        lastTap = now
        return true
    }

    // The whole decision for one pointer event: true when it must tap.
    mutating func pointer(at point: CGPoint, notches: [CGRect], now: TimeInterval, dragging: Bool,
                          sessionIsActive: @autoclosure () -> Bool) -> Bool {
        if suspended {
            // The first move can arrive before the unlock notification: it only sets the position.
            if sessionIsActive() { suspended = false; reset(point, notches: notches) }
            return false
        }
        // Dragging something across the notch is not hovering.
        if dragging { reset(point, notches: notches); return false }
        return moved(to: point, notches: notches, now: now) && sessionIsActive()
    }
}

@MainActor final class NotchHaptics {
    static let shared = NotchHaptics()
    nonisolated static let key = "faceid.notchHaptics"

    private var gate = NotchHoverGate()
    private var notches: [CGRect] = []
    private var monitor: Any?
    private var timer: Timer?
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    nonisolated static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    // On the lock screen the Fusion control gives the feedback; a switched-out user gets none.
    nonisolated static func isActive(session: [String: Any]?) -> Bool {
        guard let session else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true
            && session[kCGSessionOnConsoleKey as String] as? Bool == true
    }

    func start() {
        guard observers.isEmpty else { return }
        let local = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
        observe(local, NSApplication.didChangeScreenParametersNotification) { $0.refresh() }
        // The toggle, a restored profile and iCloud all write the same preference.
        observe(local, UserDefaults.didChangeNotification, object: UserDefaults.standard) { $0.refresh() }
        observe(local, NSApplication.didBecomeActiveNotification) {
            // Recovers even if the unlock or wake notification was missed.
            if $0.gate.suspended, Self.sessionIsActive { $0.resume() } else { $0.updateTimer() }
        }
        observe(local, NSApplication.didResignActiveNotification) { $0.updateTimer() }
        // No moves arrive while the session is locked, asleep or switched out: the pointer may
        // already be on the notch when it comes back.
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, .init("com.apple.screenIsLocked")) { $0.suspend() }
        observe(workspace, NSWorkspace.willSleepNotification) { $0.suspend() }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.suspend() }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.suspend() }
        observe(distributed, .init("com.apple.screenIsUnlocked")) { $0.resume() }
        observe(workspace, NSWorkspace.didWakeNotification) { if Self.sessionIsActive { $0.resume() } }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { if Self.sessionIsActive { $0.resume() } }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { if Self.sessionIsActive { $0.resume() } }
        gate.suspended = !Self.sessionIsActive
        refresh()
    }

    func stop() {
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
        gate.suspended = false
        apply([])
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, object: Any? = nil,
                         _ action: @escaping @MainActor (NotchHaptics) -> Void) {
        let token = center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        observers.append((center, token))
    }

    private func refresh() {
        apply(Self.enabled() ? Self.connectedNotches() : [])
    }

    static func connectedNotches() -> [CGRect] {
        NSScreen.screens.compactMap {
            NotchHoverGate.notch(frame: $0.frame, safeTop: $0.safeAreaInsets.top,
                                 left: $0.auxiliaryTopLeftArea, right: $0.auxiliaryTopRightArea)
        }
    }

    static func tap() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private func apply(_ next: [CGRect]) {
        guard next != notches else { return }
        notches = next
        resetGate()
        if notches.isEmpty {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        } else if monitor == nil {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged,
                                                                   .otherMouseDragged]) { [weak self] event in
                let dragging = event.type != .mouseMoved
                MainActor.assumeIsolated { self?.pointerMoved(dragging: dragging) }
            }
        }
        updateTimer()
    }

    // The global monitor only sees events sent to other apps. While Mugshot is in front, moves
    // outside its windows reach nobody, so the position is read instead.
    private func updateTimer() {
        // While suspended, a slow check recovers from notifications that were missed or came out of order.
        let interval: TimeInterval? = notches.isEmpty || !NSApp.isActive ? nil : gate.suspended ? 1 : 0.05
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = nil
        guard let interval else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }
        timer.tolerance = interval * 0.4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func resetGate() { gate.reset(NSEvent.mouseLocation, notches: notches) }

    private static var sessionIsActive: Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) == 0 && isActive(session: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    private func suspend() {
        gate.suspended = true
        updateTimer()
    }

    private func resume() {
        gate.suspended = false
        resetGate()
        updateTimer()
    }

    private func pointerMoved(dragging: Bool = false) {
        let wasSuspended = gate.suspended
        let tap = gate.pointer(at: NSEvent.mouseLocation, notches: notches, now: ProcessInfo.processInfo.systemUptime,
                               dragging: dragging || NSEvent.pressedMouseButtons != 0,
                               sessionIsActive: Self.sessionIsActive)
        if gate.suspended != wasSuspended { updateTimer() }
        if tap { Self.tap() }
    }
}
