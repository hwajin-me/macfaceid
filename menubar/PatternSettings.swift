// PatternSettings.swift — Settings › Patterns: everything unlocked with fingers on the trackpad (Beta).
import AppKit
import SwiftUI

/// These sheets read raw device frames, which do not follow AppKit's event focus.
/// Stop immediately on blur. Only resume after the actual sheet becomes key again.
struct TrackpadSheetFocus: NSViewRepresentable {
    let resume: () -> Void
    let pause: () -> Void
    let close: () -> Void

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.actions = self
        return view
    }
    func updateNSView(_ view: Probe, context: Context) { view.actions = self }
    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.detach(closing: true)
        view.actions = nil
    }

    final class Probe: NSView {
        var actions: TrackpadSheetFocus?
        private var activity = TrackpadSheetActivity()
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window, !activity.closed else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(focus(_:)), name: name, object: window)
            }
            for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                         .mugshotSessionInactive, .mugshotSettingsDismissed] {
                center.addObserver(self, selector: #selector(focus(_:)), name: name, object: nil)
            }
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }
        func detach(closing: Bool = false) {
            NotificationCenter.default.removeObserver(self)
            if activity.pause(closing: closing) { actions?.pause() }
        }
        @objc private func focus(_ event: Notification) {
            switch event.name {
            case .mugshotSessionInactive, .mugshotSettingsDismissed:
                detach(closing: true)
                actions?.close()
            case NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification:
                if activity.pause() { actions?.pause() }
            default: refresh()
            }
        }
        private func refresh() {
            guard activity.resume(key: window?.isKeyWindow == true, active: NSApp.isActive,
                                  onConsole: LockScreenDestination.peerSessionActive) else { return }
            actions?.resume()
        }
    }
}

/// The animated trackpad of the sheets.
struct PatternPad: NSViewRepresentable {
    var frame: PatternPadView.Frame
    var showsPoints: Bool
    /// The trackpad in millimetres.
    var size: FingerPoint
    /// The last result, with a number so that two wrong ones in a row both show.
    var result: Result?
    struct Result: Equatable { let ok: Bool; let number: Int }

    final class Coordinator { var result: Result? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> PatternPadView {
        let view = PatternPadView(frame: .zero)
        view.showsPoints = showsPoints
        return view
    }
    func updateNSView(_ view: PatternPadView, context: Context) {
        view.reduceMotion = context.environment.accessibilityReduceMotion
        view.surface = size
        view.show(frame)
        guard result != context.coordinator.result else { return }
        context.coordinator.result = result
        if let result { view.result(result.ok) } else { view.clear() }
    }
}

/// Wrong tests in a row, of either kind and across openings: a sheet must not help anyone guess.
@MainActor enum PatternTestLimit {
    private static var misses = 0
    private static var pausedUntil: TimeInterval = 0
    static var paused: Bool { pausedUntil > ProcessInfo.processInfo.systemUptime }
    static func record(_ ok: Bool) {
        misses = ok ? 0 : misses + 1
        if misses >= 5 { (misses, pausedUntil) = (0, ProcessInfo.processInfo.systemUptime + 300) }
    }
}

struct PatternsPage: View {
    @ObservedObject private var settings = Settings.shared
    @AppStorage("faceid.patternVisible") private var visible = true
    @State private var shapeSheet: FingerShapeSheet.Mode?
    @State private var pathSheet: FingerShapeSheet.Mode?

    private var ready: Bool { HelperManager.shared.sealNeeded }
    private var any: Bool { settings.limits.shape != nil || settings.limits.path != nil }

    var body: some View {
        Section {
            row("shape.title", "shape.desc", "hand.raised.fingers.spread", set: settings.limits.shape != nil, sheet: $shapeSheet) {
                change { $0.shape = nil }
            }
            row("path.title", "path.desc", "point.topleft.down.to.point.bottomright.curvepath", set: settings.limits.path != nil, sheet: $pathSheet) {
                change { $0.path = nil }
            }
            if !ready {
                note("shape.needsSetup", "info.circle", .secondary)
            }
            if any, settings.headTurn == .always || settings.limits.adminTurn || settings.limits.blink || settings.limits.gaze {
                note("shape.faceOnly", "exclamationmark.triangle.fill", mugshotWarning)
            }
        } header: {
            HStack(spacing: 6) {
                Text(L("patterns.methods"))
                Text("Beta").font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Color.orange.opacity(0.2), in: Capsule())
            }
            .accessibilityElement(children: .combine)
        } footer: {
            Text(L("patterns.footer"))
        }
        .sheet(item: $shapeSheet) { FingerShapeSheet(mode: $0) }
        .sheet(item: $pathSheet) { DrawnPatternSheet(mode: $0) }

        Section(L("patterns.use")) {
            Toggle(isOn: settings.sealed(\.patternUnlock)) {
                SettingLabel(title: L("patterns.unlock.title"), detail: L("patterns.unlock.desc"))
            }
            .disabled(!ready || !(any || settings.limits.patternUnlock))
            if ready, !any, !settings.limits.patternUnlock {
                note("patterns.unlock.needsPattern", "info.circle", .secondary)
            }
            if settings.limits.patternUnlock {
                note("patterns.unlock.warning", "exclamationmark.triangle.fill", mugshotWarning)
            }
            Toggle(isOn: $visible) {
                SettingLabel(title: L("patterns.visible.title"), detail: L("patterns.visible.desc"))
            }
        }
    }

    /// Without any pattern left, unlocking goes off too: a later one must be allowed again.
    private func change(_ edit: (inout PatternChoice) -> Void) {
        var next = settings.limits.patterns
        edit(&next)
        if next.shape == nil && next.path == nil { next.unlock = false }
        settings.sealed(\.patterns).wrappedValue = next
        // With nothing left that needs the seal it is not written by itself, yet it still holds the pattern.
        guard !ready, HelperManager.sealedLimits.patterns != next else { return }
        HelperManager.shared.sealEnrollment(threshold: settings.threshold) { _, _ in
            guard settings.limits.patterns == next else { return }
            settings.limits.patterns = HelperManager.sealedLimits.patterns
        }
    }
    private func note(_ key: String, _ symbol: String, _ color: Color) -> some View {
        Label(L(key), systemImage: symbol)
            .font(.callout).foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
    private func row(_ title: String, _ detail: String, _ symbol: String, set: Bool,
                     sheet: Binding<FingerShapeSheet.Mode?>, remove: @escaping () -> Void) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                if set {
                    Button(L("shape.test")) { sheet.wrappedValue = .test }
                        .accessibilityLabel(L("shape.test") + ": " + L(title))
                    Button(L("shape.remove"), role: .destructive, action: remove)
                        .accessibilityLabel(L("shape.remove") + ": " + L(title))
                }
                // Nothing seals it, and nothing would read it, before sudo, dialogs or unlocking are set up.
                Button(L(set ? "shape.change" : "shape.setup")) { sheet.wrappedValue = .enroll }.disabled(!ready)
                    .accessibilityLabel(L(set ? "shape.change" : "shape.setup") + ": " + L(title))
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol).font(.title3).frame(width: 26)
                    .foregroundStyle(set ? Brand.statusGreen : Color.secondary)
                    .accessibilityLabel(Text(L(set ? "ui.on" : "ui.off")))
                SettingLabel(title: L(title), detail: L(detail))
            }
        }
    }
}

struct DrawnPatternSheet: View {
    let mode: FingerShapeSheet.Mode
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = DrawnPatternSession()

    var body: some View {
        VStack(spacing: 14) {
            Text(L(mode == .enroll ? "path.sheet.enroll" : "path.sheet.test")).font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(L("path.sheet.desc"))
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            PatternPad(frame: session.frame, showsPoints: true, size: session.size, result: session.result)
                .aspectRatio(session.size.x / session.size.y, contentMode: .fit)
                .frame(height: 230)
                .accessibilityHidden(true)
            Label(L(session.message), systemImage: session.symbol)
                .foregroundStyle(session.good.map { $0 ? Brand.statusGreen : mugshotWarning } ?? Color.secondary)
                .frame(minHeight: 34)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if mode == .enroll, session.first != nil { Button(L("shape.restart")) { session.restart() } }
                Spacer()
                Button(L(mode == .enroll ? "ui.cancel-action" : "shape.done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if mode == .enroll {
                    Button(L("shape.save")) {
                        guard let pattern = session.pattern else { return }
                        Settings.shared.sealed(\.path).wrappedValue = pattern
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.pattern == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 440)
        .background(TrackpadSheetFocus(resume: { session.start(mode) }, pause: session.pause,
                                       close: { session.end(); dismiss() }))
        .onDisappear { session.end() }
    }
}

@MainActor final class DrawnPatternSession: ObservableObject {
    @Published private(set) var frame = PatternPadView.Frame()
    @Published private(set) var size = FingerPoint(x: 157.8, y: 97.8)
    @Published private(set) var result: PatternPad.Result?
    @Published private(set) var message = "path.state.start"
    @Published private(set) var symbol = "hand.point.up.left"
    @Published private(set) var good: Bool?
    /// Drawn once; the same again makes it the pattern.
    @Published private(set) var first: DrawnPattern?
    @Published private(set) var pattern: DrawnPattern?

    private var expected: DrawnPattern?
    private var mode = FingerShapeSheet.Mode.enroll
    private var listener: UUID?
    /// A real request ignores the trackpad while this is held.
    private var sheetLock: Int32?
    private var token = UUID()
    /// The trackpad in use; another one is ignored until the finger has left it.
    private var device: UInt?
    private var stroke = PatternStroke(now: 0)
    private var drawn: TimeInterval = 0
    /// The pointer stays put while a pattern is drawn.
    private var frozen = false {
        didSet { if frozen != oldValue { CGAssociateMouseAndMouseCursorPosition(frozen ? 0 : 1) } }
    }

    func start(_ mode: FingerShapeSheet.Mode) {
        guard listener == nil, pattern == nil else { return }
        self.mode = mode
        expected = mode == .test ? Settings.shared.limits.path : nil
        guard mode == .enroll || expected != nil else { return }
        if mode == .test, PatternTestLimit.paused { return say("shape.state.paused", "pause.circle", false) }
        listen()
    }
    private func listen() {
        reset()
        // Without it this could also approve a waiting request: do not read.
        if sheetLock == nil { sheetLock = FingerShapeSheetLock.take(in: Paths.supportDir) }
        guard sheetLock != nil else { return say("shape.state.unavailable", "exclamationmark.triangle", false) }
        let token = token
        listener = Trackpad.shared.listen(waiting: true) { [weak self] device, contacts, size in
            let now = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(token, device, contacts, size, now) } }
        }
        if listener == nil || Trackpad.shared.count == 0 { say("shape.state.unavailable", "exclamationmark.triangle", false) }
    }
    private func stop() {
        let previous = listener
        listener = nil
        reset()
        if let previous { Trackpad.shared.stop(previous) }
    }
    func pause() {
        guard listener != nil else { return }
        stop()
        frame = .init()
    }
    /// The sheet is gone; the lock lasts as long as it is open.
    func end() {
        stop()
        if let sheetLock { close(sheetLock) }
        sheetLock = nil
    }
    deinit {
        if let listener { Trackpad.shared.stop(listener) }
        if let sheetLock { close(sheetLock) }
        if frozen { CGAssociateMouseAndMouseCursorPosition(1) }
    }
    func restart() {
        stop()
        (first, pattern, result, frame) = (nil, nil, nil, .init())
        say("path.state.start", "hand.point.up.left", nil)
        listen()
    }
    private func reset() {
        (token, device, frozen) = (UUID(), nil, false)
        stroke = PatternStroke(now: ProcessInfo.processInfo.systemUptime)
    }
    private func show(_ ok: Bool) { result = .init(ok: ok, number: (result?.number ?? 0) + 1) }
    private func say(_ message: String, _ symbol: String, _ good: Bool?) {
        (self.message, self.symbol, self.good) = (message, symbol, good)
        // A hand is on the trackpad: VoiceOver has to say it.
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: L(message), .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func receive(_ token: UUID, _ device: UInt, _ contacts: [Int: FingerPoint], _ size: FingerPoint, _ now: TimeInterval) {
        guard listener != nil, token == self.token, self.device == nil || self.device == device,
              size.x > 0, size.y > 0 else { return }
        if contacts.isEmpty && self.device == nil { return }
        self.device = contacts.isEmpty ? nil : device
        let before = stroke.nodes.count
        let finished = stroke.update(contacts, size: size, now: now)
        frozen = stroke.drawing
        if stroke.nodes.count > before { tap() }
        if let finished {
            frame = .init(nodes: finished)
            return finish(finished)
        }
        guard contacts.isEmpty || now - drawn >= 1.0 / 60 else { return }
        drawn = now
        if self.size != size { self.size = size }
        // The last path stays until the next touch.
        frame = .init(touches: contacts.mapValues { FingerPoint(x: $0.x / size.x, y: $0.y / size.y) },
                      nodes: contacts.isEmpty ? frame.nodes : stroke.nodes, tip: stroke.tip, progress: stroke.progress(now))
    }
    private func finish(_ nodes: [Int]) {
        guard let path = DrawnPattern(nodes) else {
            show(false)
            return say("path.state.short", "exclamationmark.triangle", false)
        }
        if let expected {
            let ok = path == expected
            show(ok)
            PatternTestLimit.record(ok)
            if PatternTestLimit.paused {
                stop()
                return say("shape.state.paused", "pause.circle", false)
            }
            say(ok ? "path.state.match" : "path.state.mismatch", ok ? "checkmark.circle.fill" : "xmark.circle", ok)
        } else if let first {
            show(path == first)
            // The first one stays: only the repeat is asked for again.
            guard path == first else { return say("path.state.different", "exclamationmark.triangle", false) }
            pattern = path
            stop()
            say("path.state.ready", "checkmark.circle.fill", true)
        } else {
            first = path
            show(true)
            say("path.state.again", "arrow.counterclockwise", nil)
        }
    }
    private func tap() { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
}
