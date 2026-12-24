import CryptoKit
import Darwin
import Foundation
import Security

/// One request to the Face ID engine over its socket, made by the app itself.
///
/// Spawning the `faceid verify` client for each prompt cost a process launch (tens of
/// milliseconds before the camera even started). The app speaks the same one-line protocol
/// directly and checks the same thing the client does: the process behind the socket is this
/// user's engine, signed with this app's own certificate. Cancelling shuts the socket down: the
/// engine sees the disconnect and stops its camera at once.
final class EngineRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false
    private var finished = false

    static var socketPath: String { "\(Paths.supportDir)/faceid.sock" }

    var isRunning: Bool { lock.withLock { !finished } }
    private var isCancelled: Bool { lock.withLock { cancelled } }

    /// Sends `command` and calls `done` (on a background queue) with the engine's reply line,
    /// or nil on any failure, timeout or cancellation.
    func start(_ command: String, timeout: Double, done: @escaping @Sendable (String?) -> Void) {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        // A blocked connect or a slow signing check must not strand the UI.
        // Only the worker closes the fd; its late result cannot complete twice.
        lock.withLock { completion = done }
        let queue = DispatchQueue.global(qos: .userInteractive)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.complete(nil, timedOut: true)
        }
        queue.async { [self] in
            let reply = run(command, end: end)
            lock.withLock {
                if fd >= 0 { close(fd); fd = -1 }
            }
            complete(reply, timedOut: ProcessInfo.processInfo.systemUptime >= end)
        }
    }

    private var completion: (@Sendable (String?) -> Void)?

    private func complete(_ reply: String?, timedOut: Bool) {
        let callback = lock.withLock { () -> (@Sendable (String?) -> Void)? in
            guard !finished else { return nil }
            if timedOut {
                cancelled = true
                if fd >= 0 { shutdown(fd, SHUT_RDWR) }
            }
            finished = true
            defer { completion = nil }
            return completion
        }
        callback?(isCancelled ? nil : reply)
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if fd >= 0 { shutdown(fd, SHUT_RDWR) }
        }
    }

    private func run(_ command: String, end: Double) -> String? {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return nil }
        let proceed: Bool = lock.withLock {
            guard !cancelled else { return false }
            fd = socket
            return true
        }
        guard proceed else { close(socket); return nil }
        var noSignal: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(Self.socketPath.utf8) + [0]
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // A cancel that came while connecting found no connection to shut down: honour it here.
        guard connected == 0, !isCancelled, Self.peerIsEngine(socket), !isCancelled,
              ProcessInfo.processInfo.systemUptime < end else { return nil }

        let line = Array((command + "\n").utf8)
        let sent = line.withUnsafeBytes { send(socket, $0.baseAddress, $0.count, 0) }
        guard sent == line.count else { return nil }

        var bytes: [UInt8] = []
        while bytes.count < 1024 {
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0, !isCancelled else { return nil }
            var p = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(min(left * 1000, 100))) >= 0 else { return nil }
            if p.revents == 0 { continue }
            var byte: UInt8 = 0
            guard recv(socket, &byte, 1, 0) == 1 else { return nil }
            if byte == 10 { return String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespaces) }
            bytes.append(byte)
        }
        return nil
    }

    // MARK: peer check (as the engine's own client: same user, identifier faceid, our leaf)

    private static let leafRequirement: String? = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { return nil }
        let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
        return "identifier \"faceid\" and certificate leaf = H\"" + digest.map { String(format: "%02X", $0) }.joined() + "\""
    }()

    static func peerIsEngine(_ socket: Int32) -> Bool {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == socklen_t(MemoryLayout<audit_token_t>.size),
              token.val.1 == getuid(),
              // Unsigned development builds never fill passwords (no protected install): fail closed.
              let requirementText = leafRequirement else { return false }
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        var guest: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &guest) == errSecSuccess,
              let guest,
              SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess && EngineLocation.installed(guest)
    }
}
