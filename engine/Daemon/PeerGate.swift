import CryptoKit
import Darwin
import Foundation
import Security

final class PeerGate {
    private let requesterKey: () -> Data?
    init(requesterKey: @escaping () -> Data? = PeerGate.sealedRequesterKey) {
        self.requesterKey = requesterKey
    }
    /// The app owns the private key; privileged verification trusts only its root-sealed public key.
    private static func sealedRequesterKey() -> Data? {
        guard Config.paths.isProtectedInstall() else { return nil }
        let fd = open(Seal.defaultPath.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= 1024 * 1024 else { return nil }
        var bytes = Data(count: Int(info.st_size))
        let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard count == bytes.count,
              let plist = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              let entry = plist[String(getuid())] as? [String: Any],
              let encoded = entry["requesterKey"] as? String,
              let key = Data(base64Encoded: encoded), key.count == 32 else { return nil }
        return key
    }
    private let lock = NSLock()
    private static let outputLock = NSLock()
    private var buffer = Data()
    private var consumed: [Data: Double] = [:]
    static func line(_ value: String) {
        outputLock.lock()
        defer { outputLock.unlock() }
        try? FileHandle.standardOutput.write(contentsOf: Data((value + "\n").utf8))
    }
    // Packet: nonce(32), recipient(32), requester(32), purpose(1), expiry BE(8), name(64), request signature(64).
    func validate(
        nonce: Data, salt: Data, packet: Data, signature: Data, key: Data, purpose: UInt8,
        now: Double = Date().timeIntervalSince1970
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return validateLocked(
            nonce: nonce, salt: salt, packet: packet, signature: signature, key: key, purpose: purpose,
            now: now)
    }
    private func validateLocked(
        nonce: Data, salt: Data, packet: Data, signature: Data, key: Data, purpose: UInt8, now: Double
    ) -> Bool {
        consumed = consumed.filter { $0.value > now }
        guard nonce.count == 32, salt.count == 32, packet.count == 233, signature.count == 64,
            key.count == 32, (1...3).contains(purpose),
            packet.prefix(32) == Data(SHA256.hash(data: nonce + salt)),
            Data(packet[32..<64]) == key, packet[96] == purpose,
            consumed[nonce] == nil
        else { return false }
        let expiry = packet[97..<105].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard Double(expiry) - now > -5, Double(expiry) - now <= 35 else { return false }
        let sender = Data(packet[64..<96])
        guard sender == requesterKey(), sender != key,
            let requester = try? Curve25519.Signing.PublicKey(rawRepresentation: sender),
            let approver = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
            requester.isValidSignature(
                packet.suffix(64), for: Data("Mugshot.request.v2".utf8) + packet.prefix(169)),
            approver.isValidSignature(signature, for: Data("Mugshot.approve.v2".utf8) + packet)
        else { return false }
        consumed[nonce] = Double(expiry) + 5
        return true
    }
    func approve(key: Data?, purpose: UInt8, budget: RequestBudget) -> Bool {
        guard let key = key, key.count == 32, (1...3).contains(purpose) else { return false }
        let waitEnd = ProcessInfo.processInfo.systemUptime + min(1, budget.remaining)
        while !lock.try() {
            if budget.cancelled || ProcessInfo.processInfo.systemUptime >= waitEnd { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        defer { lock.unlock() }
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &random) == errSecSuccess else { return false }
        let nonce = Data(random)
        let token = nonce.base64EncodedString()
        Self.line("PEER_\(purpose == 2 ? "UNLOCK" : purpose == 3 ? "AUTHZ" : "SUDO") \(token)")
        let end = ProcessInfo.processInfo.systemUptime + min(32, budget.remaining)
        // The app answers "<token> PENDING" as soon as it starts asking the other Mac; without it
        // (app hung or not attached) the native prompt must not wait the whole peer budget.
        let ackEnd = ProcessInfo.processInfo.systemUptime + min(8, budget.remaining)  // app reconnect (5 s) + LAN connect
        var acknowledged = false
        // Given up (cancelled, timed out, no acknowledgement): the app withdraws the request,
        // so the other Mac does not keep asking for an operation that is over.
        var answered = false
        defer { if !answered { Self.line("PEER_CANCEL \(token)") } }
        while !budget.cancelled && ProcessInfo.processInfo.systemUptime < end {
            while let newline = buffer.firstIndex(of: 10) {
                let fields = String(decoding: buffer[..<newline], as: UTF8.self).split(separator: " ").map(
                    String.init)
                buffer.removeSubrange(...newline)
                guard fields.first == token else { continue }
                if fields.count == 2 && fields[1] == "PENDING" { acknowledged = true; continue }
                answered = true
                guard fields.count == 5, fields[1] == "APPROVED", let salt = Data(base64Encoded: fields[2]),
                    let packet = Data(base64Encoded: fields[3]), let sig = Data(base64Encoded: fields[4])
                else { return false }
                return validateLocked(
                    nonce: nonce, salt: salt, packet: packet, signature: sig, key: key, purpose: purpose,
                    now: Date().timeIntervalSince1970)
            }
            if !acknowledged && ProcessInfo.processInfo.systemUptime >= ackEnd { return false }
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            if poll(&descriptor, 1, 50) > 0 {
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
                guard count > 0 else { return false }
                buffer.append(contentsOf: bytes.prefix(count))
                guard buffer.count <= 8192 else {
                    buffer.removeAll()
                    return false
                }
            }
        }
        return false
    }
}
