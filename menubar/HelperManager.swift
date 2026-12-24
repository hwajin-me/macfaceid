// HelperManager — côté app : enregistre le daemon root (SMAppService) et lui parle
// en XPC pour activer/désactiver sudo. Remplace l'ancien Run.admin (osascript), cassé
// sur macOS 26 (authtrampoline casse l'attribution → écriture /etc/pam.d refusée).
import Foundation
import ServiceManagement
import AppKit
import Security
import CryptoKit
import Combine

final class HelperManager: ObservableObject {
    static let shared = HelperManager()
    static let sealChanged = Notification.Name("MugshotSealChanged")
    /// `unneeded`: no seal file matters because neither sudo/administrator prompts nor
    /// lock-screen unlock are set up (or no face is enrolled). Neutral, not a warning.
    /// `outdated`: the sealed face is current and Face ID works, with the settings sealed before.
    enum SealState: Equatable { case sealed, unneeded, outdated, pending, paused, failed(String) }
    @Published private(set) var sealState: SealState = .unneeded
    private var sealWork: DispatchWorkItem?
    private var sealGeneration = UUID()
    private var sealInFlight = false
    private var sealQueue: [(Double, String?, (Bool, String) -> Void)] = []
    var sealPending: Bool { sealState == .pending }
    /// The engine accepts this seal, whether or not the latest settings are in it.
    var sealUsable: Bool { sealState == .sealed || sealState == .outdated }
    /// Something privileged depends on the seal and it is not current.
    var sealNeedsAttention: Bool { sealState != .sealed && sealState != .unneeded }
    var sealMessage: String {
        switch sealState {
        case .sealed, .unneeded: return ""
        case .pending: return L("seal.pending")
        case .outdated: return L("seal.outdated")
        case .paused: return L("seal.paused")
        case .failed(let message): return String(format: L("seal.error"), message)
        }
    }
    /// sudo, administrator prompts or lock-screen unlock verify against the root seal.
    var sealNeeded: Bool {
        Status.enrolled && (Uninstaller.systemIntegrationInstalled || Settings.shared.screenUnlockEnabled)
    }
    static let sealPath = "/Library/Application Support/Mugshot/enrollment-seal.plist"
    /// Threshold the engine applies to privileged checks: never below 0.36, and the
    /// installer stores at least 0.30 (see SystemInstaller.seal).
    static let privilegedFloor = 0.36
    static func sealedThreshold(_ configured: Double) -> Double {
        min(0.9, max(0.30, configured == 0 ? privilegedFloor : configured))
    }
    private func enrollmentHash() throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: Paths.supportDir + "/embeddings.npy"))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    /// This user's entry in the root seal, or nil when there is no trustworthy seal.
    static func sealEntry() -> [String: Any]? {
        var info = stat()
        guard lstat(sealPath, &info) == 0, info.st_uid == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o022 == 0, info.st_size <= 1 << 20,
              let data = FileManager.default.contents(atPath: sealPath),
              let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return entries[String(getuid())] as? [String: Any]
    }

    /// The limits an administrator confirmed; the defaults without a readable seal.
    static var sealedLimits: SealLimits { SealLimits(sealEntry()?[SealLimits.key]) ?? SealLimits() }

    /// What sealing these settings changes for this account, in words. Shown with the banner and in
    /// the administrator dialog: a program running as the user can change both the preferences and
    /// the face file, so nobody should confirm without seeing it.
    /// Without a seal yet, what differs from the defaults is named.
    func sealChanges(threshold: Double = Settings.shared.threshold, digest: String? = nil, requiringPeer: Bool? = nil) -> [String] {
        let sealed = Self.sealEntry()
        let entry = sealed ?? ["liveness": false]
        let settings = Settings.shared
        let old = SealLimits(entry[SealLimits.key]) ?? SealLimits(), new = settings.limits
        var lines: [String] = []
        func add<V: Equatable>(_ title: String, _ from: V, _ to: V, _ text: (V) -> String) {
            if from != to { lines.append(L(title) + ": " + text(from) + " → " + text(to)) }
        }
        let onOff: (Bool) -> String = { L($0 ? "ui.on" : "ui.off") }
        // First, so that they are never lost below other changes. A replaced pattern is On on both sides: say that it changed.
        func pattern(_ title: String, was: Bool, now: Bool) {
            lines.append(L(title) + ": " + (!now ? L("ui.off") : L(was ? "shape.changed" : "ui.on")))
        }
        if old.shape != new.shape { pattern("shape.title", was: old.shape != nil, now: new.shape != nil) }
        if old.path != new.path { pattern("path.title", was: old.path != nil, now: new.path != nil) }
        add("patterns.unlock.title", old.patternUnlock, new.patternUnlock, onOff)
        if sealed != nil, let digest = digest ?? (try? enrollmentHash()), entry["sha256"] as? String != digest { lines.append(L("seal.change.faces")) }
        add("face.turn.title", Settings.HeadTurn(always: entry["liveness"] as? Bool ?? true, doubt: old.stepUp), settings.headTurn) {
            L("face.turn.\($0.rawValue)")
        }
        add("face.admin.title", old.adminTurn, new.adminTurn, onOff)
        add("face.blink.title", old.blink, new.blink, onOff)
        add("face.gaze.title", old.gaze, new.gaze, onOff)
        add("face.quick.title", old.quickWindow, new.quickWindow) {
            $0 == 0 ? L("security.wait.none") : SecurityOptions.duration($0)
        }
        add("face.attention.title", old.attention, new.attention, onOff)
        add("security.failures.title", old.failures, new.failures) {
            $0 == 0 ? L("security.failures.never") : String(format: L("security.failures.count"), $0)
        }
        add("security.pause.title", old.pauseMinutes, new.pauseMinutes) { SecurityOptions.duration($0 * 60) }
        let bar = Self.sealedThreshold(entry["minThreshold"] as? Double ?? Self.privilegedFloor)
        let wanted = Self.sealedThreshold(threshold)
        if abs(bar - wanted) > 0.005 { add("set.behavior.sensitivity", bar, wanted) { String(format: "%.2f", $0) } }
        if entry["camera"] as? String != settings.sealedPrimaryCamera { lines.append(L("seal.change.camera")) }
        if (entry["backupCamera"] as? String ?? "") != settings.backupCameraID { lines.append(L("camera.backup")) }
        add("seal.change.peer", entry["peerRequired"] as? Bool ?? false, requiringPeer ?? UserDefaults.standard.bool(forKey: "peer.required"), onOff)
        add("security.token.idle.title", old.tokenIdle, new.tokenIdle) { SecurityOptions.duration($0) }
        add("security.token.liveness.title", old.tokenLiveness, new.tokenLiveness, onOff)
        add("dialog.keychain.title", !old.skipKeychain, !new.skipKeychain, onOff)
        add("autofill.title", !old.skipSystem, !new.skipSystem, onOff)
        add("security.confirm.title", old.confirmDialogs, new.confirmDialogs, onOff)
        add("security.keychain.title", old.keychainWait, new.keychainWait) { SecurityOptions.duration($0) }
        return lines
    }

    /// Back to the settings an administrator confirmed last.
    func restoreSealed() {
        guard let entry = Self.sealEntry(), let limits = SealLimits(entry[SealLimits.key]) else { return }
        let settings = Settings.shared
        settings.limits = limits
        settings.dialogConfirm = limits.confirmDialogs
        settings.dialogKeychain = !limits.skipKeychain
        settings.autofillSystem = !limits.skipSystem
        settings.keychainGrace = Double(limits.keychainWait)
        settings.parallax = entry["liveness"] as? Bool ?? true
        if let threshold = entry["minThreshold"] as? Double { settings.threshold = threshold }
        settings.primaryCameraID = entry["camera"] as? String ?? ""
        settings.backupCameraID = entry["backupCamera"] as? String ?? ""
        if let camera = entry["camera"] as? String {
            settings.cameraIndex = Cameras.list().first { $0.uniqueID == camera }?.id ?? settings.cameraIndex
        } else {
            settings.cameraIndex = -1
        }
        MainActor.assumeIsolated { PeerApproval.shared.required = entry["peerRequired"] as? Bool ?? false }
        refreshSealState()
    }

    func refreshSealState() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.refreshSealState() }; return }
        let ownKey = MainActor.assumeIsolated { PeerApproval.shared.ownPublicKey }
        let needed = sealNeeded
        var stale = false      // the engine refuses: no seal for this enrollment
        var outdated = false   // it works, with older settings
        var failure: String?
        var info = stat()
        if !Status.enrolled {
            stale = true   // nothing to seal yet: only `unneeded` can follow
        } else if lstat(Self.sealPath, &info) != 0 {
            stale = true
        } else if info.st_uid != 0 || info.st_mode & S_IFMT != S_IFREG || info.st_mode & 0o022 != 0 {
            failure = L("seal.invalid")
        } else if let entry = Self.sealEntry() {
            let digest = try? enrollmentHash()
            let configured = Self.sealedThreshold(UserDefaults.standard.double(forKey: "faceid.threshold"))
            let camera = Settings.shared.sealedPrimaryCamera
            stale = digest == nil || entry["sha256"] as? String != digest ||
                // The engine refuses every approval made with another key than the sealed one.
                (entry["peerRequired"] as? Bool == true
                    && entry["requesterKey"] as? String != ownKey)
            outdated = entry["liveness"] as? Bool != Settings.shared.parallax ||
                entry["camera"] as? String != camera ||
                (entry["backupCamera"] as? String ?? "") != Settings.shared.backupCameraID ||
                SealLimits(entry[SealLimits.key]) != Settings.shared.limits ||
                entry["peerRequired"] as? Bool != UserDefaults.standard.bool(forKey: "peer.required") ||
                (entry["minThreshold"] as? Double).map { abs(configured - $0) > 0.005 } != false
            // The engine refuses malformed limits: that is not "older settings".
            if SealLimits(entry[SealLimits.key]) == nil { failure = L("seal.invalid") }
            // The engine treats a peer requirement without a paired key as unsealed.
            if entry["peerRequired"] as? Bool == true && entry["peerKey"] as? String == nil {
                failure = L("seal.peer.missing")
            }
        } else if FileManager.default.isReadableFile(atPath: Self.sealPath) {
            stale = true   // readable seal without an entry for this account
        } else if access(Self.sealPath, R_OK) != 0, errno == EACCES {
            stale = true   // closed to accounts it has no entry for
        } else {
            failure = L("seal.invalid")
        }
        if sealInFlight { sealState = .pending }
        else if let failure { sealState = needed ? .failed(failure) : .unneeded }
        else if !stale && !outdated { sealState = .sealed }
        else { sealState = !needed ? .unneeded : stale ? .paused : .outdated }
        NotificationCenter.default.post(name: Self.sealChanged, object: nil)
    }

    /// One line for the Test button: whether privileged checks would trust this seal.
    var sealSummary: String {
        if Paths.bundled && !InstallIntegrity.isProtected() { return L("test.seal.untrusted") }
        return sealUsable ? L("test.seal.sealed") : L("test.seal.unsealed")
    }

    func scheduleSeal(threshold: Double = UserDefaults.standard.double(forKey: "faceid.threshold")) {
        refreshSealState()
        sealWork?.cancel()
        // Changing a setting with nothing privileged set up must not ask for a password.
        guard sealNeeded else { return }
        let work = DispatchWorkItem { self.sealEnrollment(threshold: threshold == 0 ? Self.privilegedFloor : threshold) { _, _ in } }
        sealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Maps the installer's report (English, for the CLI) to a localized sentence.
    static func localizedSealFailure(_ report: String) -> String {
        let table: [(String, String)] = [
            ("peer approval requires a paired Mac", "seal.err.peer-missing"),
            ("invalid peer key", "seal.err.peer-key"),
            ("enrollment changed", "seal.err.changed"),
            ("enrollment", "seal.err.enrollment"),
            ("seal authorization denied", "seal.err.denied"),
            ("invalid authorization", "seal.err.denied"),
            ("missing caller", "seal.err.denied"),
            ("prepare seal", "seal.err.prepare"),
            ("invalid seal user or threshold", "seal.err.invalid"),
            ("seal", "seal.err.write"),
        ]
        let failures = report.split(separator: "\n").filter { $0.hasPrefix("error: ") }
        for line in failures {
            if let key = table.first(where: { line.contains($0.0) })?.1 { return L(key) }
        }
        let detail = failures.map { String($0.dropFirst("error: ".count)) }.joined(separator: "\n")
        return detail.isEmpty ? report : detail
    }

    func sealEnrollment(threshold: Double, peerKey: String? = nil, completion: @escaping (Bool, String) -> Void) {
        if sealInFlight { sealQueue.append((threshold, peerKey, completion)); return }
        sealWork?.cancel()
        // An explicit seal reads every current setting: a debounced or queued request
        // that finds the seal already current must not ask for the password again.
        if peerKey == nil {
            refreshSealState()
            if sealState == .sealed {
                completion(true, "")
                if !sealQueue.isEmpty {
                    let next = sealQueue.removeFirst()
                    sealEnrollment(threshold: next.0, peerKey: next.1, completion: next.2)
                }
                return
            }
        }
        let expected: String
        do { expected = try enrollmentHash() } catch {
            sealState = .failed(error.localizedDescription)
            NotificationCenter.default.post(name: Self.sealChanged, object: nil)
            completion(false, error.localizedDescription)
            if !sealQueue.isEmpty {
                let next = sealQueue.removeFirst()
                sealEnrollment(threshold: next.0, peerKey: next.1, completion: next.2)
            }
            return
        }
        sealInFlight = true
        let liveness = Settings.shared.parallax, limits = Settings.shared.limits.dictionary
        let peerRequired = peerKey != "" && UserDefaults.standard.bool(forKey: "peer.required")
        // All of it read once, here: what the dialog names is what gets sealed.
        let camera = Settings.shared.sealedPrimaryCamera ?? ""
        let backupCamera = Settings.shared.backupCameraID
        let reason = ([L("seal.reason")] + sealChanges(threshold: threshold, digest: expected, requiringPeer: peerRequired)).joined(separator: "\n")
        let generation = UUID(); sealGeneration = generation
        sealState = .pending
        NotificationCenter.default.post(name: Self.sealChanged, object: nil)
        let finish: (Bool, String) -> Void = { ok, report in
            guard self.sealInFlight, self.sealGeneration == generation else { return }
            let message = ok ? report : Self.localizedSealFailure(report)
            self.sealInFlight = false
            // Forget is one seal transaction. Cancelled authorization must leave policy intact.
            let peerApplied = peerKey.map {
                SettingsPolicy.peerChangeApplied($0, written: ok, entry: Self.sealEntry())
            }
            if peerKey == "", peerApplied == true {
                MainActor.assumeIsolated { PeerApproval.shared.required = false }
            }
            self.refreshSealState()
            if !ok && message != L("seal.paused") { self.sealState = .failed(message) }
            NotificationCenter.default.post(name: Self.sealChanged, object: nil)
            // Explicit peer operations report their own outcome. The settings banner
            // still describes all outstanding changes via sealState.
            let applied = peerApplied ?? (ok && self.sealState == .sealed)
            completion(applied, ok && !applied && peerKey != nil ? L("peer.pair.failed") : message)
            // Declined: changes queued behind it must not ask again at once. They stay pending in Settings.
            if !ok && message == L("seal.paused") {
                let declined = self.sealQueue.filter { $0.1 == nil }
                self.sealQueue.removeAll { $0.1 == nil }
                declined.forEach { $0.2(false, message) }
            }
            if !self.sealQueue.isEmpty {
                let next = self.sealQueue.removeFirst()
                self.sealEnrollment(threshold: next.0, peerKey: next.1, completion: next.2)
            }
        }
        withHelper({ done in self.call({ $0.prepareSeal(withReply: $1) }, done) }, needsApproval: L("seal.needs.helper")) { ok, message in
            guard ok else { finish(false, message); return }
            DispatchQueue.global(qos: .userInitiated).async {
                var auth: AuthorizationRef?
                guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess, let auth else {
                    DispatchQueue.main.async { finish(false, L("seal.auth.unavailable")) }; return
                }

                let status = "us.myong.mugshot.seal".withCString { name in
                    reason.withCString { prompt in
                        kAuthorizationEnvironmentPrompt.withCString { key in
                            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
                            var env = AuthorizationItem(name: key, valueLength: strlen(prompt), value: UnsafeMutableRawPointer(mutating: prompt), flags: 0)
                            return withUnsafeMutablePointer(to: &item) { ip in
                                withUnsafeMutablePointer(to: &env) { ep in
                                    var rights = AuthorizationRights(count: 1, items: ip)
                                    var environment = AuthorizationEnvironment(count: 1, items: ep)
                                    return AuthorizationCopyRights(auth, &rights, &environment,
                                        [.interactionAllowed, .extendRights, .preAuthorize], nil)
                                }
                            }
                        }
                    }
                }
                var form = AuthorizationExternalForm()
                guard status == errAuthorizationSuccess, AuthorizationMakeExternalForm(auth, &form) == errAuthorizationSuccess else {
                    AuthorizationFree(auth, [.destroyRights])
                    DispatchQueue.main.async { finish(false, L("seal.paused")) }; return
                }
                let data = withUnsafeBytes(of: &form) { Data($0) }
                DispatchQueue.main.async {
                    self.call({ $0.sealEnrollment(authorization: data, threshold: threshold, liveness: liveness, peerRequired: peerRequired, peerKey: peerKey, requesterKey: PeerApproval.shared.ownPublicKey, camera: camera, backupCamera: backupCamera, limits: limits, expectedSHA256: expected, reply: $1) }) { ok, message in
                        AuthorizationFree(auth, [.destroyRights])
                        finish(ok, message)
                    }
                }
            }
        }
    }

    private let plistName = "us.myong.mugshot.Helper.plist"
    private var service: SMAppService { SMAppService.daemon(plistName: plistName) }

    var isEnabled: Bool { service.status == .enabled }

    /// Chemin du binaire du daemon (à ajouter à l'Accès complet au disque sur macOS 26).
    var helperPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/MugshotHelper").path
    }

    /// Ouvre le volet Réglages › Confidentialité › Accès complet au disque.
    func openFullDiskAccess() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(u)
        }
    }

    enum Reg { case enabled, needsApproval, failed(String) }

    private func openApproval() {
        if Thread.isMainThread {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            DispatchQueue.main.async { SMAppService.openSystemSettingsLoginItems() }
        }
    }

    /// Enregistre le daemon si nécessaire. `.needsApproval` → l'utilisateur doit
    /// l'activer dans Réglages > Éléments d'ouverture (on ouvre la fenêtre).
    func ensureRegistered() -> Reg {
        switch service.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            openApproval()
            return .needsApproval
        default:
            do {
                try service.register()
                switch service.status {
                case .enabled: return .enabled
                case .requiresApproval:
                    openApproval()
                    return .needsApproval
                default: return .failed(String(format: L("helper.status.unexpected"), service.status.rawValue))
                }
            } catch {
                if service.status == .requiresApproval {
                    openApproval()
                    return .needsApproval
                }
                return .failed(error.localizedDescription)
            }
        }
    }

    func unregister() -> Bool {
        let helper = service
        guard helper.status == .enabled || helper.status == .requiresApproval else { return true }
        do { try helper.unregister(); return true } catch { return false }
    }

    /// Réenregistre explicitement le daemon après remplacement d'un build local
    /// ad-hoc (son cdhash change et macOS invalide alors l'ancien enregistrement).
    func refreshRegistration() -> Reg {
        do {
            if service.status != .notRegistered {
                try service.unregister()
            }
            try service.register()
            switch service.status {
            case .enabled:
                return .enabled
            case .requiresApproval:
                openApproval()
                return .needsApproval
            default:
                return .failed(String(format: L("helper.status.unexpected"), service.status.rawValue))
            }
        } catch {
            if service.status == .requiresApproval {
                openApproval()
                return .needsApproval
            }
            return .failed(error.localizedDescription)
        }
    }

    // MARK: XPC

    /// Construit une exigence adaptée à la signature réellement installée.
    /// - Developer ID : même Team ID que l'app.
    /// - build local ad-hoc : cdhash exact du helper embarqué.
    private func helperCodeSigningRequirement() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else { return nil }
        var selfStaticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &selfStaticCode) == errSecSuccess,
              let selfStaticCode else { return nil }

        var selfInfoRef: CFDictionary?
        guard SecCodeCopySigningInformation(selfStaticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &selfInfoRef) == errSecSuccess,
              let selfInfo = selfInfoRef as? [String: Any] else { return nil }

        if let teamID = selfInfo[kSecCodeInfoTeamIdentifier as String] as? String,
           !teamID.isEmpty {
            return "identifier \"MugshotHelper\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
        }

        if let certificates = selfInfo[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leaf = certificates.first {
            let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
            let hex = digest.map { String(format: "%02X", $0) }.joined()
            return "identifier \"MugshotHelper\" and certificate leaf = H\"\(hex)\""
        }

        var helperCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: helperPath) as CFURL, [], &helperCode) == errSecSuccess,
              let helperCode,
              SecStaticCodeCheckValidity(helperCode, [], nil) == errSecSuccess else { return nil }
        var helperInfoRef: CFDictionary?
        guard SecCodeCopySigningInformation(helperCode, SecCSFlags(rawValue: kSecCSSigningInformation), &helperInfoRef) == errSecSuccess,
              let helperInfo = helperInfoRef as? [String: Any],
              let cdhash = helperInfo[kSecCodeInfoUnique as String] as? Data else { return nil }
        return "cdhash H\"\(cdhash.map { String(format: "%02x", $0) }.joined())\""
    }

    private func newConnection() -> NSXPCConnection? {
        guard let requirement = helperCodeSigningRequirement() else { return nil }
        let c = NSXPCConnection(machServiceName: kMugshotHelperMachService, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: MugshotHelperProtocol.self)
        c.setCodeSigningRequirement(requirement)
        c.resume()
        return c
    }

    private func call(_ invoke: @escaping (MugshotHelperProtocol, @escaping (Bool, String) -> Void) -> Void,
                      _ done: @escaping (Bool, String) -> Void) {
        guard let c = newConnection() else { done(false, L("helper.proxy.unavailable")); return }
        let onceLock = NSLock()
        var finished = false
        let finish: (Bool, String) -> Void = { ok, msg in
            let shouldRun = onceLock.withLock { () -> Bool in
                guard !finished else { return false }
                finished = true
                return true
            }
            guard shouldRun else { return }
            DispatchQueue.main.async { c.invalidate(); done(ok, msg) }
        }
        let proxy = c.remoteObjectProxyWithErrorHandler { err in
            finish(false, String(format: L("helper.connection.error"), err.localizedDescription))
        } as? MugshotHelperProtocol
        guard let proxy else { finish(false, L("helper.proxy.unavailable")); return }
        invoke(proxy) { ok, msg in
            finish(ok, msg)
        }
    }

    /// Active sudo via le daemon root. `done` appelé sur le main thread.
    /// Asks an administrator to confirm (system prompt; blocking, call off the main thread) and
    /// returns the external form the helper re-checks, plus the ref to free after the call.
    private func adminConfirmation() -> (AuthorizationRef, Data)? {
        var auth: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess, let auth else { return nil }
        let status = "us.myong.mugshot.seal".withCString { name -> OSStatus in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { ip in
                var rights = AuthorizationRights(count: 1, items: ip)
                return AuthorizationCopyRights(auth, &rights, nil, [.interactionAllowed, .extendRights, .preAuthorize], nil)
            }
        }
        var form = AuthorizationExternalForm()
        guard status == errAuthorizationSuccess, AuthorizationMakeExternalForm(auth, &form) == errAuthorizationSuccess else {
            AuthorizationFree(auth, [.destroyRights]); return nil
        }
        return (auth, withUnsafeBytes(of: &form) { Data($0) })
    }
    func enableSudo(_ done: @escaping (Bool, String) -> Void) {
        authorizedCall({ $0.enableSudo(authorization: $1, withReply: $2) }, done)
    }
    func enableTouchID(_ done: @escaping (Bool, String) -> Void) {
        probe { ok, message in
            guard ok else { done(false, message); return }
            self.authorizedCall({ $0.enableTouchID(authorization: $1, withReply: $2) }, done)
        }
    }
    func setReattachFirst(_ enabled: Bool, _ done: @escaping (Bool, String) -> Void) {
        probe { ok, message in
            guard ok else { done(false, message); return }
            self.authorizedCall({ $0.setReattachFirst(enabled, authorization: $1, withReply: $2) }, done)
        }
    }
    /// Settings › System Components: install (after an administrator confirms) or remove one part.
    func setComponent(_ component: Int, enabled: Bool, _ done: @escaping (Bool, String) -> Void) {
        guard enabled else {
            call({ $0.setComponent(component, enabled: false, authorization: Data(), withReply: $1) }, done)
            return
        }
        authorizedCall({ $0.setComponent(component, enabled: true, authorization: $1, withReply: $2) }, done)
    }
    private func authorizedCall(
        _ invoke: @escaping (MugshotHelperProtocol, Data, @escaping (Bool, String) -> Void) -> Void,
        _ done: @escaping (Bool, String) -> Void
    ) {
        // The seal right must exist before the system can prompt for it.
        call({ $0.prepareSeal(withReply: $1) }) { ok, message in
            guard ok else { done(false, message); return }
            DispatchQueue.global(qos: .userInitiated).async {
                guard let (auth, data) = self.adminConfirmation() else {
                    DispatchQueue.main.async { done(false, L("seal.auth.unavailable")) }; return
                }
                DispatchQueue.main.async {
                    self.call({ invoke($0, data, $1) }) { ok, message in
                        AuthorizationFree(auth, [.destroyRights])
                        done(ok, message)
                    }
                }
            }
        }
    }
    func disableSudo(_ done: @escaping (Bool, String) -> Void) {
        call({ $0.disableSudo(withReply: $1) }, done)
    }
    /// Désinstallation : sudo, écran verrouillé, plugin d'autorisation, puis reçus du paquet.
    func uninstallSystem(_ done: @escaping (Bool, String) -> Void) {
        disableSudo { ok, message in
            guard ok else { done(ok, message); return }
            self.call({ $0.finishUninstall(withReply: $1) }) { finished, detail in
                // A failed final step (e.g. rights still wrapped) must stop the uninstall.
                done(finished, finished ? message : message + "\n" + detail)
            }
        }
    }

    /// Seulement l'étape finale (sceau, droit de scellement, reçus) : pour qui n'avait
    /// activé que le déverrouillage de l'écran, sans sudo ni invites administrateur.
    func finishUninstall(_ done: @escaping (Bool, String) -> Void) {
        call({ $0.finishUninstall(withReply: $1) }, done)
    }

    /// Le helper a-t-il le droit d'écrire dans /etc/pam.d ? Ne modifie rien.
    func checkAccess(_ done: @escaping (Bool, String) -> Void) {
        call({ $0.checkAccess(withReply: $1) }, done)
    }

    /// Exécute une opération privilégiée en s'assurant d'abord que le helper existe.
    ///
    /// Installé par le paquet, `sudo` est branché par l'Installeur lui-même : aucun
    /// helper n'a jamais été enregistré. Tout appel XPC partait alors vers un service
    /// inexistant et échouait — le bouton « Désactiver » comme la désinstallation
    /// semblaient ne rien faire. Passer par ici garantit qu'on l'enregistre au besoin,
    /// et que l'appelant reçoit un motif exploitable au lieu d'une erreur de connexion.
    func withHelper(_ action: @escaping (@escaping (Bool, String) -> Void) -> Void,
                    needsApproval: String = L("uninstall.needs.helper"),
                    _ done: @escaping (Bool, String) -> Void) {
        guard !isEnabled else { action(done); return }
        switch ensureRegistered() {
        case .enabled:
            action(done)
        case .needsApproval:
            done(false, needsApproval)
        case .failed(let message):
            done(false, message)
        }
    }

    /// Teste uniquement le canal XPC; ne modifie pas la configuration PAM.
    func probe(_ done: @escaping (Bool, String) -> Void) {
        call({ proxy, finish in
            proxy.version { version in
                let matches = version == kMugshotHelperVersion
                finish(matches, String(format: matches ? L("helper.version.reachable") : L("helper.version.incompatible"), version))
            }
        }, done)
    }
}
