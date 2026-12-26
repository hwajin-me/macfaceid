import Foundation
import Combine
import LocalAuthentication

extension Notification.Name {
    static let mugshotSessionInactive = Notification.Name("MugshotSessionInactive")
    static let mugshotSettingsDismissed = Notification.Name("MugshotSettingsDismissed")
    static let mugshotAuthenticationChanged = Notification.Name("MugshotAuthenticationChanged")
}

/// One pending Apple authentication per settings control. A cancelled reply can arrive
/// after the user has returned and started another request.
@MainActor final class SettingsAuthentication: ObservableObject {
    @Published private var current: (id: UUID, context: LAContext)?
    private var inactive: AnyCancellable?
    private let makeContext: () -> LAContext
    var pending: Bool { current != nil }

    init(makeContext: @escaping () -> LAContext = { LAContext() }) {
        self.makeContext = makeContext
        inactive = NotificationCenter.default.publisher(for: .mugshotSessionInactive)
            .merge(with: NotificationCenter.default.publisher(for: .mugshotSettingsDismissed))
            .sink { [weak self] _ in self?.cancel() }
    }

    func evaluate(_ reason: String, completion: @escaping (Bool, Error?) -> Void) {
        guard !pending else { return }
        let context = makeContext()
        let id = UUID()
        current = (id, context)
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] ok, error in
            DispatchQueue.main.async {
                guard let self, self.current?.id == id else { return }
                self.current = nil
                completion(ok, error)
            }
        }
    }

    func cancel() {
        guard let context = current?.context else { return }
        current = nil
        context.invalidate()
    }
}

/// A detached sheet may still have a queued AppKit focus notification.
struct TrackpadSheetActivity {
    private(set) var listening = false
    private(set) var closed = false

    mutating func resume(key: Bool, active: Bool, onConsole: Bool) -> Bool {
        guard !closed, !listening, key, active, onConsole else { return false }
        listening = true
        return true
    }

    mutating func pause(closing: Bool = false) -> Bool {
        if closing { closed = true }
        defer { listening = false }
        return listening
    }
}

/// Decisions shared by the overview, search and the diagnostic previews.
enum SettingsPolicy {
    static let cameraTerms = ["camera", "primary", "backup", "카메라", "기본", "보조"]

    enum FaceDestination { case faces, data, security, recognition }

    static func faceDestination(_ query: String, data: [String], security: [String],
                                recognition: [String]) -> FaceDestination {
        func contains(_ terms: [String]) -> Bool {
            terms.contains { !$0.isEmpty && query.localizedStandardContains($0) }
        }
        // Specific actions take precedence over a generic prefix like “face recognition”.
        if contains(["history", "images", "privacy", "data", "기록", "이미지", "개인정보", "데이터"] + data) { return .data }
        if contains(["head", "turn", "blink", "gaze", "attention", "고개", "깜박임", "시선"] + security) { return .security }
        if contains(cameraTerms + ["confidence", "정확도"] + recognition) { return .recognition }
        return .faces
    }

    static func incomingStatus(enabled: Bool, browsing: Bool, listening: Bool, failure: String?) -> String {
        guard enabled else { return "ui.off" }
        if let failure { return failure }
        return browsing && listening ? "ui.ready-local" : "ui.paused"
    }

    static func sudoStatus(installed: Bool, mode: String, ready: Bool) -> String {
        guard installed else { return "menu.capability.setup" }
        guard mode != "off" else { return "ui.off" }
        return ready ? "home.terminal.on" : "home.privileged.paused"
    }

    enum ApprovalPath {
        case sudo(installed: Bool, mode: String)
        case admin(installed: Bool, mode: String)
        case lock(enabled: Bool, access: Bool, password: Bool)

        var usesFace: Bool {
            switch self {
            case let .sudo(installed, mode), let .admin(installed, mode):
                return installed && mode != "off"
            case let .lock(enabled, access, password):
                return enabled && access && password
            }
        }
    }

    // An unrelated preference can become outdated while the administrator confirms
    // a peer operation. Only a successful write and a verified entry confirm it.
    static func peerChangeApplied(_ requested: String, written: Bool, entry: [String: Any]?) -> Bool {
        guard written, let entry else { return false }
        if requested.isEmpty {
            return entry["peerKey"] == nil && entry["peerRequired"] as? Bool == false
        }
        return entry["peerKey"] as? String == requested
    }
}

/// Discovery may outlive a cancellation. A request owns its slot until its own
/// callback claims it or the caller withdraws it.
struct PeerDiscoveryWait {
    private var pending: (id: UUID, nonce: Data)?
    var busy: Bool { pending != nil }

    mutating func reserve(_ nonce: Data) -> UUID? {
        guard pending == nil else { return nil }
        let id = UUID()
        pending = (id, nonce)
        return id
    }

    mutating func claim(_ id: UUID) -> Bool {
        guard pending?.id == id else { return false }
        pending = nil
        return true
    }

    mutating func cancel(_ nonce: Data? = nil) {
        if nonce == nil || pending?.nonce == nonce { pending = nil }
    }
}

/// Install callbacks only after the final connection check. A rejected start
/// must report failure immediately, even though there is no connection to finish.
struct PeerConnectionCallbacks {
    var onStarted: (() -> Void)?
    let reply: (Bool) -> Void

    func admitted(_ allowed: Bool) -> Self? {
        guard allowed else { reply(false); return nil }
        return self
    }
}

/// A refresh may be followed by a user-requested probe. Only the current
/// generation may publish a snapshot, start that probe or display its reply.
struct DiagnosticCycle {
    private(set) var generation = UUID()
    private(set) var refreshing = false
    private(set) var refreshPending = false

    // Coalesce notifications arriving while a snapshot or a probe is in flight.
    mutating func requestUpdate(running: Bool) -> Bool {
        if refreshing || running {
            refreshPending = true
            return false
        }
        return true
    }

    mutating func beginRefresh() -> UUID {
        generation = UUID()
        refreshPending = false
        refreshing = true
        return generation
    }

    mutating func acceptRefresh(_ id: UUID) -> Bool {
        guard refreshing, id == generation else { return false }
        refreshing = false
        return true
    }

    mutating func cancel() {
        refreshPending = false
        generation = UUID()
        refreshing = false
    }
}
