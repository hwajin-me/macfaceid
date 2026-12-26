import AppKit
import CryptoKit
import LocalAuthentication
import Network
import Security
import SwiftUI

/// This Mac's approver identity, the key other Macs pin in their seal. One Ed25519 key
/// per Mac and account, kept in this Mac's Keychain (never synced) and reused across
/// launches: a new key per process broke every pairing at the next relaunch.
enum PeerSigningKey {
    private static let service = "us.myong.mugshot.peer-signing"
    private static let account = "signing-key"
    private static var legacyQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }
    private static var dataProtectionQuery: [String: Any] {
        var query = legacyQuery
        query[kSecUseDataProtectionKeychain as String] = true
        return query
    }

    private static func load(createIfMissing: Bool) -> Curve25519.Signing.PrivateKey? {
        for base in [dataProtectionQuery, legacyQuery] {
            var query = base
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            // Read at the lock screen too: never put a Keychain dialog behind loginwindow.
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { continue }
            if status == errSecMissingEntitlement && base[kSecUseDataProtectionKeychain as String] != nil { continue }
            guard status == errSecSuccess, let data = result as? Data else { return nil }
            return try? Curve25519.Signing.PrivateKey(rawRepresentation: data)
        }
        guard createIfMissing, store(Curve25519.Signing.PrivateKey()) else { return nil }
        return load(createIfMissing: false)
    }

    static func loadOrCreate() -> Curve25519.Signing.PrivateKey? {
        load(createIfMissing: true)
    }

    @discardableResult
    private static func store(_ key: Curve25519.Signing.PrivateKey) -> Bool {
        // A failed read can mean a temporarily locked keychain. Never destroy the
        // persisted identity here; explicit account rotation owns deletion.
        var query = dataProtectionQuery
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecAttrSynchronizable as String] = false
        query[kSecValueData as String] = key.rawRepresentation
        var status = SecItemAdd(query as CFDictionary, nil)
        // Ad hoc development builds have no application identifier (same fallback as
        // LoginPasswordStore): the login keychain stays local to this account.
        if status == errSecMissingEntitlement {
            var fallback = legacyQuery
            fallback[kSecAttrSynchronizable as String] = false
            fallback[kSecValueData as String] = key.rawRepresentation
            status = SecItemAdd(fallback as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    @discardableResult
    static func delete() -> Bool {
        [SecItemDelete(dataProtectionQuery as CFDictionary), SecItemDelete(legacyQuery as CFDictionary)].allSatisfy {
            $0 == errSecSuccess || $0 == errSecItemNotFound || $0 == errSecMissingEntitlement
        }
    }
}

// Peers approve sudo or a local lock-screen fallback. Passwords remain local.
@MainActor final class PeerApproval: ObservableObject {
    static let shared = PeerApproval()
    static let port: NWEndpoint.Port = 47681
    private static let serviceType = "_mugshot._tcp"
    private let defaults = UserDefaults.standard
    private var key = PeerSigningKey.loadOrCreate()
    private var browser: NWBrowser?
    @Published private var discovered: Set<NWBrowser.Result> = []
    @Published private var ready = false
    private var listener: NWListener?
    private var started = false
    @Published private var connection: NWConnection?
    private var generation = UUID()
    private var expires = ContinuousClock.now
    /// An incoming peer must prove a paired key quickly; until then it holds the single
    /// connection slot only for `handshakeLimit`, not the full approval lifetime.
    private var authenticated = false
    // An unauthenticated peer loses the slot quickly.
    private static let handshakeLimit: TimeInterval = 8
    /// Called once the outgoing connection to the other Mac is up: the engine waits only 8 s for
    /// this before macOS shows its own prompt, so an offline Mac cannot hold the prompt.
    private var outbound: PeerConnectionCallbacks?
    private var engineNonce = Data()
    private(set) var engineProof: String?
    /// The approver key pinned in this account's root seal.
    nonisolated static var sealedPeerKey: String? { HelperManager.sealEntry()?["peerKey"] as? String }
    /// The seal makes the engine wait for a paired Mac on sudo, administrator prompts
    /// and the lock screen, whatever the local toggles say.
    nonisolated static var sealRequiresPeer: Bool {
        guard let entry = HelperManager.sealEntry() else { return false }
        return entry["peerRequired"] as? Bool == true && entry["peerKey"] is String
    }
    /// Locked side: the engine asks for a paired Mac (PEER_UNLOCK) only when the seal requires
    /// it, so only the seal lets this Mac request an unlock approval. `faceid.peerUnlock`
    /// (`unlockEnabled`) is the approver-side switch and never starts anything here.
    private var unlockAllowed: Bool {
        Self.sealRequiresPeer && LockScreenDestination.sessionIsEligible
    }
    @Published private(set) var pairedKey = PeerApproval.sealedPeerKey
    @Published private(set) var pairing = false
    private var pairingCandidate: (key: Data, host: String)?
    private var statusLabel: NSTextField?
    /// This Mac's approver key, for pairing by hand (`mugshotctl seal --peer-key`).
    var ownPublicKey: String { publicKey.base64EncodedString() }
    private var purpose: PeerProof.Purpose = .sudo
    private var incomingRequest = false
    private var replay = PeerReplayCache()
    private var approvalTimes: [TimeInterval] = []
    private var context: LAContext?
    private var statusPanel: NSPanel?
    @Published private(set) var pairingUntil: ContinuousClock.Instant?
    private var acceptingPair: Bool { pairingUntil.map { ContinuousClock.now < $0 } ?? false }

    func togglePairingWindow() {
        guard enabled else { return }
        if pairingUntil != nil { pairingUntil = nil; return }
        guard canReceive else { return }
        let limit = ContinuousClock.now + .seconds(120)
        pairingUntil = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            if self?.pairingUntil == limit { self?.pairingUntil = nil }
        }
    }

    // A browser can run solely for outgoing requests. Its readiness alone says
    // nothing about this Mac accepting incoming requests.
    @Published private var listenerReady = false
    @Published private(set) var availabilityIssue: String?
    @Published private(set) var status = ""
    var canReceive: Bool { enabled && ready && listenerReady && availabilityIssue == nil }
    var incomingStatus: String {
        L(SettingsPolicy.incomingStatus(enabled: enabled, browsing: ready, listening: listenerReady,
                                        failure: availabilityIssue))
    }
    @Published var enabled = UserDefaults.standard.bool(forKey: "peer.enabled") {
        didSet { defaults.set(enabled, forKey: "peer.enabled"); configure() }
    }
    @Published var unlockEnabled = UserDefaults.standard.bool(forKey: "faceid.peerUnlock") {
        didSet { defaults.set(unlockEnabled, forKey: "faceid.peerUnlock"); finish(false) }
    }
    @Published var required = UserDefaults.standard.bool(forKey: "peer.required") {
        didSet {
            defaults.set(required, forKey: "peer.required")
            if required != oldValue { configure() }
        }
    }
    @Published var address = UserDefaults.standard.string(forKey: "peer.bonjourService") ?? "" {
        didSet {
            guard oldValue != address else { return }
            defaults.set(address, forKey: "peer.bonjourService")
            finish(false)
            status = ""
        }
    }
    @objc private func addressDefaultsChanged() {
        let configured = defaults.string(forKey: "peer.bonjourService") ?? ""
        if address != configured { address = configured }
    }

    private static func label(_ purpose: PeerProof.Purpose) -> String {
        switch purpose {
        case .sudo: return "sudo"
        case .unlock: return L("ui.screen-unlock")
        case .authorization: return L("ui.admin-request")
        case .pair: return L("peer.purpose.pair")
        }
    }

    /// Outgoing requests are needed whenever a peer is required (sealed or set here), even with
    /// "Allow requests from my Macs" off; that switch only governs the incoming listener.
    private var active: Bool { enabled || required || Self.sealRequiresPeer }

    private var available: Bool {
        active && key != nil && (LockScreenDestination.peerSessionActive || unlockAllowed) &&
            NSScreen.screens.contains { screen in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
                return CGDisplayIsAsleep(number.uint32Value) == 0
            }
    }
    private var publicKey: Data { key?.publicKey.rawRepresentation ?? Data() }

    // Service labels are routing hints only. The full key is checked after connection.
    private static func serviceName(_ key: String) -> String {
        "Mugshot-" + fingerprint(key).replacingOccurrences(of: " ", with: "")
    }

    private var routes: [String: NWEndpoint] {
        var result = [String: NWEndpoint]()
        for entry in discovered {
            guard case let .service(name, _, _, _) = entry.endpoint,
                  name.hasPrefix("Mugshot-"), name.count == 40,
                  name.suffix(32).allSatisfy({ $0.isHexDigit }),
                  name != Self.serviceName(ownPublicKey) else { continue }
            result[name] = entry.endpoint
        }
        return result
    }

    var nearby: [String] { routes.keys.sorted() }
    private var destination: String { Self.sealedPeerKey.map(Self.serviceName) ?? address }
    private func endpoint() -> NWEndpoint? { routes[destination] }

    private var observing = false

    func start() {
        guard !observing else { return }
        observing = true
        addressDefaultsChanged()
        NotificationCenter.default.addObserver(self, selector: #selector(addressDefaultsChanged),
                                               name: UserDefaults.didChangeNotification, object: defaults)
        NotificationCenter.default.addObserver(self, selector: #selector(sealUpdated), name: HelperManager.sealChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(displayChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(self, selector: #selector(suspend), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(self, selector: #selector(configure), name: name, object: nil)
        }
        let dist = DistributedNotificationCenter.default()
        dist.addObserver(self, selector: #selector(suspend), name: .init("com.apple.screenIsLocked"), object: nil)
        dist.addObserver(self, selector: #selector(configure), name: .init("com.apple.screenIsUnlocked"), object: nil)
        configure()
    }

    func stop() {
        observing = false
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        suspend()
    }

    @objc private func displayChanged() {
        guard availabilityIssue == "ui.waiting-session", !busy, LockScreenDestination.peerSessionActive else { return }
        configure()
    }

    @objc func suspend() {
        pairingUntil = nil
        generation = UUID()
        listener?.cancel()
        listener = nil
        finish(false)
        browser?.cancel()
        browser = nil
        discovered.removeAll()
        ready = false
        listenerReady = false
        availabilityIssue = nil
        status = ""
    }

    /// Tries again later after a failure (a login item often starts before the network is up):
    /// 15 s, doubling to 10 minutes. Any suspend or configure meanwhile replaces it.
    private var retryDelay: TimeInterval = 15
    private func resetRetryIfReady() {
        // A healthy browser alone must not reset repeated listener failures.
        if ready && (!enabled || listenerReady) { retryDelay = 15 }
    }
    private func retryLater() {
        let token = generation, delay = retryDelay
        retryDelay = min(delay * 2, 600)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // While locked, unlocking or the next request starts it again.
            guard let self, token == self.generation, LockScreenDestination.peerSessionActive else { return }
            // Not in the middle of a request, but not forgotten either.
            guard !self.busy else { self.retryLater(); return }
            self.configure()
        }
    }

    // Wake and fast user switching can precede both the console change and display wake.
    // A later suspend/configure invalidates the whole retry chain.
    private func retrySession(remaining: Int = 5) {
        guard remaining > 0 else { return }
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, token == self.generation, self.active else { return }
            guard !self.busy, LockScreenDestination.peerSessionActive, self.available else {
                self.retrySession(remaining: remaining - 1)
                return
            }
            self.configure()
        }
    }

    @objc func configure() {
        suspend()
        guard observing, active else { return }
        if key == nil { key = PeerSigningKey.loadOrCreate() }
        guard key != nil else { availabilityIssue = "ui.listener-unavailable"; retryLater(); return }
        guard available else {
            availabilityIssue = "ui.waiting-session"
            retrySession()
            return
        }
        let token = generation
        let discovery = NWBrowser(for: .bonjour(type: Self.serviceType, domain: "local."),
                                  using: Self.parameters())
        discovery.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self, token == self.generation else { return }
                self.discovered = results
            }
        }
        discovery.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, token == self.generation else { return }
                switch state {
                case .ready:
                    self.ready = true
                    self.resetRetryIfReady()
                case .waiting:
                    self.ready = false
                    self.discovered.removeAll()
                    self.pairingUntil = nil
                case .failed:
                    self.suspend()
                    self.availabilityIssue = "ui.listener-unavailable"
                    self.retryLater()
                default: break
                }
            }
        }
        browser = discovery
        discovery.start(queue: .main)
        // From the lock screen only this Mac's own request goes out: nothing is accepted there.
        guard enabled else { return }
        guard LockScreenDestination.peerSessionActive else {
            retrySession()
            return
        }
        do {
            let server = try NWListener(using: Self.parameters(), on: Self.port)
            let name = Self.serviceName(ownPublicKey)
            server.service = NWListener.Service(name: name, type: Self.serviceType, domain: "local.")
            server.newConnectionHandler = { [weak self] c in
                MainActor.assumeIsolated {
                    guard let self, token == self.generation else { c.cancel(); return }
                    self.begin(c)
                }
            }
            server.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, token == self.generation else { return }
                    switch state {
                    case .ready:
                        self.listenerReady = true
                        self.resetRetryIfReady()
                    case .failed:
                        self.suspend()
                        self.availabilityIssue = "ui.listener-unavailable"
                        self.retryLater()
                    default:
                        self.listenerReady = false
                        self.pairingUntil = nil
                    }
                }
            }
            listener = server
            server.start(queue: .main)
        } catch {
            suspend()
            availabilityIssue = "ui.listener-unavailable"
            retryLater()
        }
    }

    private enum Failure: Error { case unavailable, pinMismatch }
    private static func parameters() -> NWParameters {
        let p = NWParameters.tcp
        p.includePeerToPeer = false
        p.prohibitExpensivePaths = true
        p.prohibitedInterfaceTypes = [.cellular, .loopback, .other]
        (p.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        return p
    }

    private func trusted(_ bytes: Data) async throws {
        guard bytes.count == 32, bytes != publicKey else { throw Failure.unavailable }
    }

    private func check(_ c: NWConnection) throws -> String {
        guard connection === c, ContinuousClock.now < expires, available, ready,
              (incomingRequest || purpose != .unlock) ? LockScreenDestination.peerSessionActive : unlockAllowed,
              let path = c.currentPath, path.status == .satisfied,
              case let .hostPort(.ipv4(remote), _) = path.remoteEndpoint,
              case let .hostPort(.ipv4(local), _) = path.localEndpoint,
              let ip = LocalSubnet.ipv4(remote.debugDescription),
              let here = LocalSubnet.ipv4(local.debugDescription) else { throw Failure.unavailable }
        let nets = LocalSubnet.interfaces()
        guard path.availableInterfaces.contains(where: { iface in
            guard [.wifi, .wiredEthernet].contains(iface.type), path.usesInterfaceType(iface.type),
                  let net = nets[iface.name] else { return false }
            return net.address == here && net.accepts(ip)
        }) else { throw Failure.unavailable }
        return remote.debugDescription
    }

    func abortRequest() {
        discoveryWait.cancel()
        if outbound != nil { finish(false) }
    }

    /// Locking the screen suspends the local discovery and listener.
    /// A request made from the lock screen restarts it and waits at most `seconds`.
    private func whenConnected(within seconds: Double, _ body: @escaping (Bool) -> Void) {
        if ready, endpoint() != nil { body(true); return }
        guard active, connection == nil else { body(false); return }
        if !ready { configure() }
        let token = generation
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        Task { @MainActor in
            while ContinuousClock.now < deadline {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard token == self.generation else { body(false); return }
                if self.ready, self.endpoint() != nil { body(true); return }
            }
            body(false)
        }
    }

    /// The engine grants ~35 s for this step (VERIFY_LOCK included): at most 5 s to
    /// restart the peer stack, then PeerProof.lifetime (30 s) for the approval itself.
    private static let reconnectBudget: Double = 5
    /// The request still waiting for the peer stack: withdrawn, it is never sent.
    @Published private var discoveryWait = PeerDiscoveryWait()

    func request(nonce: Data, purpose requestedPurpose: PeerProof.Purpose = .sudo,
                 onStarted: (() -> Void)? = nil, _ reply: @escaping (Bool) -> Void) {
        addressDefaultsChanged()
        // A sealed requirement is enough: the engine only asks when the seal demands a
        // peer, so a local toggle turned off must not silently deny it.
        guard nonce.count == 32, requestedPurpose != .pair,
              requestedPurpose == .unlock ? (unlockAllowed && Self.sealedPeerKey != nil)
                : ((required || Self.sealRequiresPeer) && LockScreenDestination.peerSessionActive),
              connection == nil, !pairing, let ticket = discoveryWait.reserve(nonce) else { reply(false); return }
        whenConnected(within: Self.reconnectBudget) { [weak self] ready in
            guard let self, self.discoveryWait.claim(ticket) else { reply(false); self?.restWhileLocked(); return }
            guard ready, self.available, self.ready, self.connection == nil,
                  let target = self.endpoint() else { reply(false); self.restWhileLocked(); return }
            self.engineNonce = nonce
            self.engineProof = nil
            self.purpose = requestedPurpose
            self.begin(NWConnection(to: target, using: Self.parameters()),
                       outgoing: PeerConnectionCallbacks(onStarted: onStarted, reply: reply))
        }
    }

    private static func nameKey(_ service: String) -> String { "peer.label." + service }

    func localName(for service: String) -> Binding<String> {
        let key = Self.nameKey(service)
        return Binding(get: { self.defaults.string(forKey: key) ?? "" }, set: { value in
            self.objectWillChange.send()
            self.defaults.set(String(value.prefix(64)), forKey: key)
        })
    }

    var pairedService: String? { pairedKey.map(Self.serviceName) }
    var busy: Bool { pairing || connection != nil || discoveryWait.busy }
    var discovering: Bool { ready }

    // A short, independent browse never replaces the listener or starts an approval.
    static func discover(_ name: String) async -> String {
        let scan = NWBrowser(for: .bonjour(type: serviceType, domain: "local."), using: parameters())
        scan.start(queue: .main)
        defer { scan.cancel() }
        for _ in 0..<20 {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return "" }
            if case .failed = scan.state { return L("ui.listener-unavailable") }
            if scan.browseResults.contains(where: {
                if case let .service(found, _, _, _) = $0.endpoint { return found == name }
                return false
            }) { return L("prefs.found") }
        }
        if case .ready = scan.state { return L("prefs.absent") }
        return L("ui.listener-unavailable")
    }

    func pair() {
        addressDefaultsChanged()
        guard !busy, enabled, Self.sealedPeerKey == nil, nearby.contains(address) else { return }
        let selected = address
        pairing = true
        status = L("ui.checking-peer")
        whenConnected(within: 10) { [weak self] ready in
            guard let self else { return }
            guard ready, self.available, self.ready, self.connection == nil, self.address == selected, Self.sealedPeerKey == nil,
                  let target = self.endpoint() else {
                self.pairing = false
                self.status = L("peer.pair.unreachable")
                return
            }
            self.engineNonce = PeerProof.challenge()
            self.engineProof = nil
            self.pairingCandidate = nil
            self.purpose = .pair
            let reply: (Bool) -> Void = { [weak self] ok in
                guard let self else { return }
                let candidate = self.pairingCandidate
                self.pairingCandidate = nil
                guard ok, let candidate else {
                    self.pairing = false
                    if self.status != L("peer.pin.mismatch") { self.status = L("peer.pair.failed") }
                    return
                }
                // Not from inside finish(): the alert runs a nested event loop.
                let session = self.generation
                DispatchQueue.main.async {
                    self.confirmPairing(candidate.key, host: candidate.host, selected: selected, session: session)
                }
            }
            self.begin(NWConnection(to: target, using: Self.parameters()),
                       outgoing: PeerConnectionCallbacks(onStarted: nil, reply: reply))
        }
    }

    private func confirmPairing(_ peer: Data, host: String, selected: String, session: UUID) {
        func current() -> Bool {
            session == generation && LockScreenDestination.peerSessionActive &&
                enabled && selected == address && Self.sealedPeerKey == nil &&
                selected == Self.serviceName(peer.base64EncodedString())
        }
        guard current() else { pairing = false; status = L("ui.closed"); return }
        let alert = NSAlert()
        alert.messageText = String(format: L("peer.trust.title"), host)
        alert.informativeText = String(format: L("peer.trust.body"), Self.fingerprint(peer.base64EncodedString()))
        alert.addButton(withTitle: L("peer.trust.confirm"))
        alert.addButton(withTitle: L("ui.cancel-action"))
        guard alert.runModal() == .alertFirstButtonReturn, current() else { pairing = false; status = L("ui.closed"); return }
        HelperManager.shared.sealEnrollment(threshold: Settings.shared.threshold, peerKey: peer.base64EncodedString()) { [weak self] ok, message in
            guard let self else { return }
            self.pairing = false
            self.refreshPairing()
            self.status = ok && self.pairedKey == peer.base64EncodedString() ? L("peer.paired") : message
        }
    }

    func forget(_ expected: String, apply: @escaping () -> Void) {
        guard !busy, expected == Self.sealedPeerKey else { refreshPairing(); return }
        pairing = true
        HelperManager.shared.sealEnrollment(threshold: Settings.shared.threshold, peerKey: "") { [weak self] ok, message in
            guard let self else { return }
            self.pairing = false
            self.refreshPairing()
            if ok && self.pairedKey == nil {
                self.defaults.removeObject(forKey: Self.nameKey(Self.serviceName(expected)))
                self.address = ""
                self.configure()
                self.status = L("peer.forgotten")
                self.pairingUntil = nil
                apply()
            } else {
                self.status = message.isEmpty ? L("peer.pair.failed") : message
            }
        }
    }

    func refreshPairing() {
        let key = Self.sealedPeerKey
        if pairedKey != key { pairedKey = key }
    }

    /// Short, comparable form of a key (both Macs show it).
    static func fingerprint(_ base64: String) -> String {
        let digest = SHA256.hash(data: Data(base64Encoded: base64) ?? Data(base64.utf8))
        return digest.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private func begin(_ c: NWConnection, outgoing: PeerConnectionCallbacks? = nil) {
        let incoming = outgoing == nil
        let allowed = connection == nil && available && ready &&
            (!incoming || (!busy && LockScreenDestination.peerSessionActive))
        let callbacks = outgoing?.admitted(allowed)
        guard allowed else {
            c.cancel()
            if !incoming { restWhileLocked() }
            return
        }
        outbound = callbacks
        connection = c
        authenticated = !incoming
        incomingRequest = incoming
        expires = .now + .seconds(PeerProof.lifetime)
        status = L("ui.checking-peer")
        started = false
        // Show the request as soon as the connection starts: the code follows the
        // approver's hello, but a silent wait looked like nothing was happening.
        if !incoming { showPanel(String(format: L("ui.peer-contacting"), Self.label(purpose), destination)) }
        c.stateUpdateHandler = { [weak self, weak c] state in
            MainActor.assumeIsolated {
                guard let self, let c, self.connection === c else { return }
                switch state {
                case .ready where !self.started:
                    self.started = true
                    if !incoming {
                        let notify = self.outbound?.onStarted
                        self.outbound?.onStarted = nil
                        notify?()
                    }
                    Task { @MainActor in
                        do {
                            _ = try self.check(c)
                            if incoming { try await self.respond(c) } else { try await self.ask(c) }
                            _ = try self.check(c)
                            self.finish(true)
                        } catch {
                            if self.connection === c {
                                self.finish(false)
                                if case Failure.pinMismatch = error { self.status = L("peer.pin.mismatch") }
                            }
                        }
                    }
                case .failed, .cancelled: self.finish(false)
                default: break
                }
            }
        }
        c.pathUpdateHandler = { [weak self, weak c] _ in
            MainActor.assumeIsolated {
                guard let self, let c, self.connection === c, self.started else { return }
                if (try? self.check(c)) == nil { self.finish(false) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + PeerProof.lifetime) { [weak self, weak c] in
            if let self, let c, self.connection === c { self.finish(false) }
        }
        if incoming {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.handshakeLimit) { [weak self, weak c] in
                if let self, let c, self.connection === c, !self.authenticated { self.finish(false) }
            }
        }
        c.start(queue: .main)
    }

    /// The engine gave up on this request (scan cancelled or timed out): withdraw it, which
    /// closes the other Mac's prompt too.
    func cancel(nonce: Data) {
        discoveryWait.cancel(nonce)
        guard connection != nil, engineNonce == nonce, outbound != nil else { return }
        finish(false)
    }

    private func finish(_ approved: Bool) {
        guard let c = connection else { return }
        let reply = outbound?.reply
        outbound = nil
        connection = nil
        context?.invalidate()
        context = nil
        statusPanel?.orderOut(nil)
        statusPanel = nil
        statusLabel = nil
        c.cancel()
        status = approved ? L("ui.approved") : L("ui.closed")
        reply?(approved)
        restWhileLocked()
    }

    /// A request from the lock screen started discovery: it ends with that request.
    private func restWhileLocked() {
        DispatchQueue.main.async { [self] in
            guard !LockScreenDestination.peerSessionActive, connection == nil, !discoveryWait.busy, browser != nil else { return }
            suspend()
        }
    }

    /// The seal can start or end the need for discovery without any setting changing here.
    @objc private func sealUpdated() {
        refreshPairing()
        guard !busy, LockScreenDestination.peerSessionActive, active != (browser != nil || availabilityIssue != nil) else { return }
        configure()
    }

    private func receive(_ count: Int, _ c: NWConnection) async throws -> Data {
        var result = Data()
        while result.count < count {
            _ = try check(c)
            let remaining = count - result.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                c.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, _, error in
                    guard error == nil, let data, !data.isEmpty else {
                        cont.resume(throwing: Failure.unavailable); return
                    }
                    cont.resume(returning: data)
                }
            }
            result.append(chunk)
        }
        return result
    }

    private func send(_ data: Data, _ c: NWConnection) async throws {
        _ = try check(c)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    @MainActor private func ask(_ c: NWConnection) async throws {
        guard let key else { throw Failure.unavailable }
        let requestedAddress = destination
        let random = engineNonce
        guard random.count == 32 else { throw Failure.unavailable }
        try await send(random, c)
        let hello = try await receive(64, c)
        let peer = Data(hello.suffix(32))
        // Pairing is how a new key gets pinned; every other request must match the seal.
        if purpose != .pair {
            guard let pinned = Self.sealedPeerKey, pinned == peer.base64EncodedString() else {
                throw Failure.pinMismatch
            }
        }
        try await trusted(peer)
        let host = try check(c)
        guard Self.serviceName(peer.base64EncodedString()) == requestedAddress, destination == requestedAddress else { throw Failure.unavailable }
        let nonce = PeerProof.boundNonce(random, salt: Data(hello.prefix(32)))
        let packet = try PeerProof.request(nonce, to: peer, from: key, purpose: purpose)
        showPanel(String(format: L("ui.peer-code"), Self.label(purpose), host, PeerProof.code(packet)))
        try await send(packet, c)
        let signature = try await receive(PeerProof.responseSize, c)
        guard PeerProof.valid(signature, packet: packet, recipient: peer, purpose: purpose, deviceID: publicKey),
              replay.consume(packet) else { throw Failure.unavailable }
        try await trusted(peer)
        _ = try check(c)
        try await send(Data([1]), c)
        _ = try check(c)
        guard destination == requestedAddress else {
            throw Failure.unavailable
        }
        if purpose == .pair {
            pairingCandidate = (peer, host)   // sealed only after the user confirms (pair())
        } else {
            engineProof = [Data(hello.prefix(32)), packet, signature].map { $0.base64EncodedString() }.joined(separator: " ")
        }
    }

    /// One panel per outgoing request, created when the connection starts and updated
    /// with the comparison code once the approver answered.
    private func showPanel(_ message: String) {
        if let statusLabel { statusLabel.stringValue = message; return }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 94),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = L("ui.peer-waiting")
        let label = NSTextField(labelWithString: message)
        label.frame = NSRect(x: 20, y: 15, width: 300, height: 60)
        label.font = .monospacedSystemFont(ofSize: 16, weight: .medium)
        label.alignment = .center
        label.maximumNumberOfLines = 3
        panel.contentView?.addSubview(label)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.center()
        panel.orderFrontRegardless()
        statusPanel = panel
        statusLabel = label
    }

    @MainActor private func respond(_ c: NWConnection) async throws {
        guard let key else { throw Failure.unavailable }
        let random = try await receive(32, c)
        let salt = PeerProof.challenge()
        try await send(salt + publicKey, c)
        let packet = try await receive(PeerProof.requestSize, c)
        let nonce = PeerProof.boundNonce(random, salt: salt)
        guard let sender = PeerProof.sender(of: packet, nonce: nonce, recipient: publicKey) else { throw Failure.unavailable }
        guard enabled, let kind = PeerProof.purpose(of: packet),
              (kind == .pair ? acceptingPair : Self.sealedPeerKey == sender.base64EncodedString()) else { throw Failure.unavailable }
        try await trusted(sender)
        authenticated = true
        let host = try check(c)
        let now = ProcessInfo.processInfo.systemUptime
        approvalTimes.removeAll { now - $0 >= 300 }
        guard approvalTimes.count < 5, approvalTimes.last.map({ now - $0 >= 10 }) ?? true else { throw Failure.unavailable }
        approvalTimes.append(now)
        let auth = LAContext()
        context = auth
        guard let requestedPurpose = PeerProof.purpose(of: packet), replay.consume(packet) else { throw Failure.unavailable }
        // Approver side: answer another Mac's lock-screen request only when allowed here.
        if requestedPurpose == .unlock, !unlockEnabled { throw Failure.unavailable }
        let reason = String(format: L("ui.peer-reason"), Self.label(requestedPurpose), PeerProof.name(packet), host, PeerProof.code(packet))
        // Read ahead for the other Mac's last byte: without a pending read, its hanging up (sudo
        // interrupted) goes unnoticed and this prompt stays, holding the only connection.
        let acknowledged = Task { @MainActor [weak self] () throws -> Bool in
            guard let self else { return false }
            do { return try await self.receive(1, c) == Data([1]) } catch {
                if self.connection === c { self.finish(false) }
                throw error
            }
        }
        guard try await auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { throw Failure.unavailable }
        guard enabled, (requestedPurpose == .pair ? acceptingPair : Self.sealedPeerKey == sender.base64EncodedString()) else { throw Failure.unavailable }
        try await trusted(sender)
        _ = try check(c)
        guard PeerProof.fresh(packet), requestedPurpose != .unlock || unlockEnabled else { throw Failure.unavailable }
        if requestedPurpose == .pair { pairingUntil = nil }
        try await send(PeerProof.approval(packet, by: key), c)
        guard try await acknowledged.value else { throw Failure.unavailable }
    }
}

/// Approval by another Mac, as sections of the settings Form.
struct PeerOptions: View {
    @ObservedObject private var peer = PeerApproval.shared
    let apply: () -> Void
    @State private var copied = false
    @State private var removing: String?
    @State private var checking: String?
    @State private var discovery: (name: String, result: String, date: Date)?

    var body: some View {
        Group {
            Section {
                if let key = peer.pairedKey, let name = peer.pairedService {
                    Label(L("peer.paired"), systemImage: "checkmark.seal.fill")
                        .foregroundStyle(Brand.statusGreen)
                    TextField(L("prefs.alias"), text: peer.localName(for: name))
                    Text(String(format: L("peer.own-key.fingerprint"), PeerApproval.fingerprint(key)))
                        .font(.callout.monospaced()).textSelection(.enabled)
                    if peer.discovering {
                        Label(L(peer.nearby.contains(name) ? "prefs.found" : "prefs.absent"),
                              systemImage: "network")
                    }
                    HStack {
                        Button(L("prefs.browse")) { checking = name }
                            .disabled(checking != nil)
                        if checking == name { ProgressView().controlSize(.small) }
                        Spacer()
                        Button(L("peer.forget"), role: .destructive) { removing = key }
                    }
                    .task(id: checking) {
                        guard checking == name else { return }
                        discovery = nil
                        let result = await PeerApproval.discover(name)
                        guard !Task.isCancelled, checking == name, peer.pairedService == name else { return }
                        discovery = (name, result, Date())
                        checking = nil
                    }
                    if let discovery, discovery.name == name {
                        LabeledContent(L("prefs.lastCheck")) {
                            Text(discovery.result)
                            Text(discovery.date, style: .time).monospacedDigit()
                        }.font(.callout).foregroundStyle(.secondary)
                    }
                    Text(L("prefs.browseHelp")).font(.caption).foregroundStyle(.secondary)
                } else if peer.enabled {
                    Picker("Bonjour", selection: $peer.address) {
                        Text(L("ui.mugshot-select-mac")).tag("")
                        ForEach(peer.nearby, id: \.self) { name in Text(name).tag(name) }
                        if !peer.address.isEmpty && !peer.nearby.contains(peer.address) {
                            Text(peer.address + " · " + L("prefs.absent")).tag(peer.address)
                        }
                    }
                    Button(L("peer.pair")) { peer.pair() }
                        .disabled(!peer.nearby.contains(peer.address))
                } else {
                    Text(L("prefs.enable"))
                }
                if peer.pairedKey != nil || peer.required {
                    Toggle(isOn: $peer.required.onChange {
                        HelperManager.shared.scheduleSeal(threshold: Settings.shared.threshold)
                        apply()
                    }) {
                        SettingLabel(title: L("prefs.required"), detail: L("prefs.scope"))
                    }.disabled(peer.pairedKey == nil && !peer.required)
                }
                if !peer.status.isEmpty {
                    Text(peer.status).font(.callout).foregroundStyle(.secondary)
                }
                if !peer.enabled, let issue = peer.availabilityIssue {
                    Text(L(issue)).font(.callout).foregroundStyle(.secondary)
                }
                if peer.pairing { ProgressView().controlSize(.small) }
                if peer.enabled || peer.required || PeerApproval.sealRequiresPeer {
                    Button(L("ui.retry-connection-setup")) { peer.configure() }.buttonStyle(.link)
                }
            } header: { Text(L("diag.peer")) } footer: {
                Text(L(peer.pairedKey == nil ? "ui.mugshot-pair-help" : "prefs.single"))
            }

            Section {
                Toggle(isOn: $peer.enabled) {
                    SettingLabel(title: L("ui.allow-approval-requests-from-my-macs"), detail: peer.incomingStatus)
                }
                if peer.enabled {
                    Toggle(isOn: $peer.unlockEnabled) {
                        SettingLabel(title: L("peer.unlock.approve"), detail: L("peer.unlock.approve.help"))
                    }
                    HStack {
                        Button(peer.pairingUntil == nil ? L("ui.mugshot-allow-pair") : L("ui.mugshot-stop-pair")) {
                            peer.togglePairingWindow()
                        }.disabled(!peer.canReceive && peer.pairingUntil == nil)
                        if let limit = peer.pairingUntil {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                let seconds = max(0, ContinuousClock.now.duration(to: limit).components.seconds)
                                Text(String(format: "%d:%02d", Int(seconds / 60), Int(seconds % 60)))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: { Text(L("prefs.receive")) }

            if !peer.ownPublicKey.isEmpty {
                Section {
                    DisclosureGroup(L("peer.own-key")) {
                        Text(peer.ownPublicKey).font(.caption.monospaced()).textSelection(.enabled)
                        Button(copied ? L("peer.copied") : L("peer.copy-key")) {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(peer.ownPublicKey, forType: .string)
                        }
                    }
                    Text(String(format: L("peer.own-key.fingerprint"), PeerApproval.fingerprint(peer.ownPublicKey)))
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .disabled(peer.busy)
        .confirmationDialog(L("peer.forget"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { key in
            Button(L("peer.forget"), role: .destructive) { peer.forget(key, apply: apply) }
            Button(L("ui.cancel-action"), role: .cancel) {}
        } message: { key in
            Text(String(format: L("peer.paired.with"), PeerApproval.fingerprint(key)) + "\n" + L("prefs.remove"))
        }
        .onChange(of: peer.nearby) { _, _ in discovery = nil }
        .onChange(of: peer.discovering) { _, _ in discovery = nil }
        .onChange(of: peer.pairedKey) { _, _ in checking = nil; discovery = nil; removing = nil }
        .onDisappear { checking = nil }
        .onReceive(NotificationCenter.default.publisher(for: .mugshotSessionInactive)) { _ in
            checking = nil
            discovery = nil
            removing = nil
        }
        .onAppear { peer.refreshPairing() }
        .onReceive(NotificationCenter.default.publisher(for: HelperManager.sealChanged)) { _ in peer.refreshPairing() }
    }
}
