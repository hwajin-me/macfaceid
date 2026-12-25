import AppKit

/// The pad below the notch while a request accepts patterns. It reads the trackpad only to draw:
/// the engine reads it too and alone decides.
final class PatternOverlay {
    private struct Hand {
        let started: TimeInterval
        var hold: FingerHold?
        var stroke: PatternStroke?
    }
    private let window: NSWindow, pad: PatternPadView
    private let shapes: Bool, paths: Bool
    private let origin: () -> CGPoint
    private let attach: (NSWindow) -> Void
    private let lockDirectory = NSString(string: "~/Library/Application Support/faceid").expandingTildeInPath
    private var hands: [UInt: Hand] = [:]
    private var listener: UUID?
    private let began = ProcessInfo.processInfo.systemUptime
    private var drawn: TimeInterval = 0
    /// Shown on request, or since a pattern was begun.
    private var visible = false, pinned = false, ended = false
    private var hiding: DispatchWorkItem?

    /// `origin`: the middle of the top edge, asked again whenever the pad appears.
    init(shapes: Bool, paths: Bool, visible: Bool, accent: NSColor, scale: CGFloat, reduceMotion: Bool,
         origin: @escaping () -> CGPoint, attach: @escaping (NSWindow) -> Void) {
        (self.shapes, self.paths, self.origin, self.attach) = (shapes, paths, origin, attach)
        let size = CGSize(width: 226 * scale, height: 140 * scale)
        pad = PatternPadView(frame: CGRect(origin: .zero, size: size))
        (pad.onDark, pad.accent, pad.showsPoints) = (true, accent, paths)
        (pad.concealed, pad.reduceMotion) = (!visible, reduceMotion)
        window = NSWindow(contentRect: pad.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        // Not in screenshots or a shared screen: it would show the pattern.
        window.sharingType = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        window.contentView = pad
        listener = Trackpad.shared.listen { [weak self] device, contacts, size in
            let now = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { self?.receive(device, contacts, size, now) }
        }
    }

    /// Nothing but a pattern can answer: keep the pad up.
    func invite() {
        pinned = true
        appear()
    }
    func result(_ ok: Bool) {
        guard !ended else { return }
        if ok { finish() }
        if visible { pad.result(ok) }
        vanish(after: ok ? 0.7 : 1.1)
    }
    func close() {
        finish()
        vanish(after: 0)
    }
    private func finish() {
        ended = true
        if let listener { Trackpad.shared.stop(listener) }
        listener = nil
    }

    private func receive(_ device: UInt, _ contacts: [Int: FingerPoint], _ size: FingerPoint, _ now: TimeInterval) {
        guard !ended, size.x > 0, size.y > 0 else { return }
        guard let started = Trackpad.shared.started(device) else { hands[device] = nil; return }
        let start = max(began, started)
        var hand = hands[device].flatMap { $0.started == started ? $0 : nil }
            ?? Hand(started: started, hold: shapes ? FingerHold(now: start) : nil, stroke: paths ? PatternStroke(now: start) : nil)
        let points = hand.stroke?.nodes.count ?? 0
        _ = hand.hold?.update(contacts, now: now)
        let path = hand.stroke?.update(contacts, size: size, now: now)
        hands[device] = hand
        // Felt as each point is taken, as in Settings: the path can be drawn without looking.
        // Before the frame limit, and not while the app's own sheet (which taps too) is open.
        if visible, (hand.stroke?.nodes.count ?? 0) > points {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        let holding = hand.hold?.progress ?? 0, drawing = hand.stroke?.drawing == true
        // Moving the pointer or scrolling must not bring it up.
        let active = holding > 0.12 || drawing
        guard active || path != nil || contacts.isEmpty || visible else { return }
        guard active || path != nil || contacts.isEmpty || now - drawn >= 1.0 / 60 else { return }
        drawn = now
        // The app's own sheet is open and shows the same fingers.
        if active, !visible {
            guard !FingerShapeSheetLock.isHeld(in: lockDirectory) else { return }
            appear()
        }
        guard visible else { return }
        pad.surface = size
        // A finished path stays until the engine has answered, or until the next touch.
        if let path {
            pad.show(.init(nodes: path))
            return vanish(after: 0.8)
        }
        if contacts.isEmpty {
            pad.show(.init(nodes: pad.frameShown.nodes))
            if pad.frameShown.nodes.isEmpty { vanish(after: 0.6) }
            return
        }
        if active { hiding?.cancel() }
        let touches = contacts.mapValues { FingerPoint(x: $0.x / size.x, y: $0.y / size.y) }
        pad.show(.init(touches: touches, nodes: hand.stroke?.nodes ?? [], tip: hand.stroke?.tip,
                       progress: max(holding, hand.stroke?.progress(now) ?? 0)))
    }

    private func appear() {
        hiding?.cancel()
        guard !visible, !ended else { return }
        visible = true
        pad.clear()
        let top = origin()
        let target = CGPoint(x: top.x - window.frame.width / 2, y: top.y - window.frame.height)
        let slide: CGFloat = pad.reduceMotion ? 0 : 14
        // Still fading out: it comes back from where it is.
        if !window.isVisible {
            window.alphaValue = 0
            window.setFrameOrigin(CGPoint(x: target.x, y: target.y + slide))
        }
        window.orderFrontRegardless()
        attach(window)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = pad.reduceMotion ? 0.1 : 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
            window.animator().setFrameOrigin(target)
        }
    }
    /// The notch moved to another display.
    func reposition() {
        guard visible else { return }
        let top = origin()
        window.setFrameOrigin(CGPoint(x: top.x - window.frame.width / 2, y: top.y - window.frame.height))
    }
    private func vanish(after delay: TimeInterval) {
        hiding?.cancel()
        guard visible else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard ended || !pinned else { return pad.clear() }
            visible = false
            let window = window
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.16
                window.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                // It may have been asked for again meanwhile.
                if self?.visible != true { window.orderOut(nil) }
            })
        }
        hiding = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
