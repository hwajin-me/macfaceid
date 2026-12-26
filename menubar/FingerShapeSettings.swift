// FingerShapeSettings.swift — the sheet of Settings › Patterns that records and tests a hand shape (Beta).
import AppKit
import SwiftUI

/// Reads the trackpad only while this sheet is open. Saving goes through the administrator seal.
struct FingerShapeSheet: View {
    enum Mode: String, Identifiable {
        case enroll, test
        var id: String { rawValue }
    }
    let mode: Mode
    @Environment(\.dismiss) private var dismiss
    @StateObject private var session = FingerShapeSession()

    var body: some View {
        VStack(spacing: 14) {
            Text(L(mode == .enroll ? "shape.sheet.enroll" : "shape.sheet.test")).font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(L(mode == .enroll ? "shape.sheet.enroll.desc" : "shape.sheet.test.desc"))
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            pad
            Label(L(session.message), systemImage: session.symbol)
                .foregroundStyle(session.good.map { $0 ? Brand.statusGreen : mugshotWarning } ?? Color.secondary)
                .frame(minHeight: 34)
                .fixedSize(horizontal: false, vertical: true)
            if mode == .enroll {
                HStack(spacing: 6) {
                    ForEach(0..<FingerShapeSession.samples, id: \.self) { i in
                        Circle().fill(i < session.count ? Color.accentColor : Color.secondary.opacity(0.25))
                            .frame(width: 8, height: 8)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel(Text(String(format: L("shape.progress"), session.count, FingerShapeSession.samples)))
            }
            HStack {
                if mode == .enroll, session.count > 0 { Button(L("shape.restart")) { session.restart() } }
                Spacer()
                Button(L(mode == .enroll ? "ui.cancel-action" : "shape.done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if mode == .enroll {
                    Button(L("shape.save")) {
                        guard let shape = session.shape else { return }
                        Settings.shared.sealed(\.shape).wrappedValue = shape
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(session.shape == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 440)
        .background(TrackpadSheetFocus(resume: { session.start(mode) }, pause: session.stop,
                                       close: { session.end(); dismiss() }))
        .onDisappear { session.end() }
    }

    private var pad: some View {
        PatternPad(frame: session.frame, showsPoints: false, size: session.size, result: session.result)
            .aspectRatio(session.size.x / session.size.y, contentMode: .fit)
            .frame(height: 230)
            .accessibilityHidden(true)
    }
}

@MainActor final class FingerShapeSession: ObservableObject {
    static let samples = 3
    struct Touch: Equatable { let id: Int; let point: FingerPoint }

    @Published private(set) var touches: [Touch] = []
    @Published private(set) var size = FingerPoint(x: 157.8, y: 97.8)
    @Published private(set) var progress = 0.0
    @Published private(set) var message = "shape.state.place"
    @Published private(set) var symbol = "hand.raised.fingers.spread"
    @Published private(set) var good: Bool?
    @Published private(set) var shape: FingerShape?
    @Published private var placed: [[FingerPoint]] = []
    var count: Int { placed.count }

    @Published private(set) var result: PatternPad.Result?
    var frame: PatternPadView.Frame {
        .init(touches: Dictionary(uniqueKeysWithValues: touches.map {
            ($0.id, FingerPoint(x: $0.point.x / size.x, y: $0.point.y / size.y))
        }), progress: progress)
    }
    private func show(_ ok: Bool) { result = .init(ok: ok, number: (result?.number ?? 0) + 1) }

    private var mode = FingerShapeSheet.Mode.enroll
    private var expected: FingerShape?
    private var listener: UUID?
    /// A real request ignores the trackpad while this is held.
    private var sheetLock: Int32?
    /// Frames still queued from before a restart are told apart by this.
    private var token = UUID()
    /// The trackpad in use; another one is ignored until all fingers have left it.
    private var device: UInt?
    private var hold = FingerHold(now: 0)
    private var drawn: TimeInterval = 0

    func start(_ mode: FingerShapeSheet.Mode) {
        guard listener == nil, shape == nil else { return }
        self.mode = mode
        expected = mode == .test ? Settings.shared.limits.shape : nil
        guard mode == .enroll || expected != nil else { return }
        if mode == .test, PatternTestLimit.paused { return paused() }
        listen()
    }
    private func listen() {
        reset()
        // Without it these fingers could also approve a waiting request: do not read them.
        if sheetLock == nil { sheetLock = FingerShapeSheetLock.take(in: Paths.supportDir) }
        guard sheetLock != nil else { return say("shape.state.unavailable", "exclamationmark.triangle", false) }
        let token = token
        listener = Trackpad.shared.listen(waiting: true) { [weak self] device, contacts, size in
            let now = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(token, device, contacts, size, now) } }
        }
        // One connected later is picked up; touching it replaces this.
        if listener == nil || Trackpad.shared.count == 0 { say("shape.state.unavailable", "exclamationmark.triangle", false) }
    }
    func stop() {
        if let listener { Trackpad.shared.stop(listener) }
        listener = nil
        reset()
    }
    /// The sheet is gone; the lock lasts as long as it is open, even between samples.
    func end() {
        stop()
        if let sheetLock { close(sheetLock) }
        sheetLock = nil
    }
    deinit {
        if let listener { Trackpad.shared.stop(listener) }
        if let sheetLock { close(sheetLock) }
    }
    func restart() {
        stop()
        (placed, shape, result) = ([], nil, nil)
        say("shape.state.place", "hand.raised.fingers.spread", nil)
        listen()
    }
    /// Only one count is right once a first sample or a shape to test is there.
    private func freshHold() -> FingerHold {
        FingerHold(now: ProcessInfo.processInfo.systemUptime, count: expected?.points.count ?? placed.first?.count)
    }
    private func reset() {
        token = UUID()
        (touches, progress, device) = ([], 0, nil)
        hold = freshHold()
    }
    private func paused() {
        stop()
        say("shape.state.paused", "pause.circle", false)
    }
    private func say(_ message: String, _ symbol: String, _ good: Bool?, announce: Bool = true) {
        guard message != self.message || good != self.good || announce else { return }
        (self.message, self.symbol, self.good) = (message, symbol, good)
        guard announce else { return }
        // Hands are on the trackpad: VoiceOver has to say it.
        var text = L(message)
        if mode == .enroll, count > 0 { text += ". " + String(format: L("shape.progress"), count, Self.samples) }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func receive(_ token: UUID, _ device: UInt, _ contacts: [Int: FingerPoint], _ size: FingerPoint, _ now: TimeInterval) {
        guard listener != nil, token == self.token, self.device == nil || self.device == device else { return }
        if contacts.isEmpty && self.device == nil { return }
        self.device = contacts.isEmpty ? nil : device
        let finished = hold.update(contacts, now: now)
        // The hold sees every frame, the window about thirty a second.
        if contacts.isEmpty || finished != nil || now - drawn >= 1.0 / 30 {
            drawn = now
            if self.size != size { self.size = size }
            let row = contacts.sorted { $0.key < $1.key }.map { Touch(id: $0.key, point: $0.value) }
            if row != touches { touches = row }
            if progress != hold.progress { progress = hold.progress }
            if finished == nil { guide(contacts.count) }
        }
        if let finished { finish(finished) }
    }
    /// What to do next, without talking over the last result until fingers are down again.
    private func guide(_ fingers: Int) {
        guard shape == nil, fingers > 0 else { return }
        if hold.progress > 0 {
            say("shape.state.hold", "hand.raised.fingers.spread", nil, announce: false)
        } else if hold.needsLift {
            if ["shape.state.hold", "shape.state.place", "shape.state.unavailable"].contains(message) {
                say("shape.state.lift", "arrow.up.circle", nil, announce: false)
            }
        } else if fingers > FingerShape.counts.upperBound {
            say("shape.state.count", "hand.raised.fingers.spread", nil, announce: false)
        }
    }
    private func finish(_ finished: [FingerPoint]) {
        if let expected {
            let ok = expected.matches(finished)
            show(ok)
            PatternTestLimit.record(ok)
            if PatternTestLimit.paused { return paused() }
            say(ok ? "shape.state.match" : "shape.state.mismatch", ok ? "checkmark.circle.fill" : "xmark.circle", ok)
            if ok { tap() }
        } else if mode == .enroll, shape == nil {
            add(finished)
        }
    }
    private func add(_ finished: [FingerPoint]) {
        guard let first = FingerShape(placed.first ?? finished) else {
            show(false)
            return say("shape.state.close", "exclamationmark.triangle", false)
        }
        guard first.distinctive else { show(false); return say("shape.state.plain", "exclamationmark.triangle", false) }
        // A sample that does not fit is asked for again; the good ones stay.
        let next = placed + [finished]
        guard let enrolled = FingerShape.enroll(next) else {
            show(false)
            return say("shape.state.different", "exclamationmark.triangle", false)
        }
        placed = next
        show(true)
        tap()
        if placed.count == Self.samples {
            shape = enrolled
            stop()
            say("shape.state.ready", "checkmark.circle.fill", true)
        } else {
            // From here on the same number of fingers is expected, once these have lifted.
            if placed.count == 1 { hold.expect(finished.count) }
            say("shape.state.again", "arrow.counterclockwise", nil)
        }
    }
    private func tap() { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
}
