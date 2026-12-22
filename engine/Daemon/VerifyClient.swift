import CryptoKit
import Darwin
import Foundation
import Security

enum VerifyClient {
    static func command(_ args: [String]) -> String {
        if args.contains("--lock") { return "VERIFY_LOCK" }
        // The app, for an open SecurityAgent password dialog (administrator or login keychain).
        if args.contains("--dialog-keychain") { return "VERIFY_DIALOG keychain" }
        if args.contains("--dialog-admin") { return "VERIFY_DIALOG admin" }
        if args.contains("--dialog-system") { return "VERIFY_DIALOG system" }
        if args.contains("--authorization") { return "VERIFY_AUTHZ" }
        if args.contains("--sudo") { return "VERIFY_SUDO" }
        return "VERIFY"
    }
    static func timeout(_ args: [String]) -> Double {
        if args.contains("--lock") { return sealRequiresPeer() ? 45 : 7 }
        if args.contains("--authorization") || args.contains("--sudo") || args.contains("--dialog-admin")
            || args.contains("--dialog-keychain") || args.contains("--dialog-system")
        { return sealRequiresPeer() ? 50 : 12 }
        return 115
    }
    /// Only lengthens the wait for a paired-Mac approval; the engine enforces the seal itself.
    static func sealRequiresPeer() -> Bool {
        guard let data = try? Data(contentsOf: Seal.defaultPath, options: .mappedIfSafe),
            data.count <= 1 << 20,
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any],
            let entry = plist[String(getuid())] as? [String: Any]
        else { return false }
        return (entry["peerRequired"] as? Bool) == true
    }
    static func transportError(_ message: String = String(cString: strerror(errno))) -> Int32 {
        FileHandle.standardError.write(Data("ERR \(message)\n".utf8))
        return 2
    }
    static func run(_ args: [String]) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return transportError() }
        defer { close(fd) }
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        guard var address = UnixSocket.address(Config.socketPath.path) else { return transportError() }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            return transportError()
        }
        // The app types the saved login password on "OK" at the lock screen: only the signed engine of
        // this user may answer, never another process that bound the socket.
        guard EnginePeer.trusted(fd) else {
            return transportError("the process behind the socket is not the signed Mugshot engine")
        }
        UnixSocket.send(fd, command(args))
        guard let reply = UnixSocket.line(fd, seconds: timeout(args)) else {
            return transportError("Operation timed out")
        }
        print(reply)
        return reply == "OK" ? 0 : reply == "CANCEL" ? 3 : 1
    }
}

/// Socket peer check shared with pam/engine_peer.h: same user, code identifier "faceid", signed
/// with this binary's own leaf certificate. A development binary outside a protected install,
/// signed ad hoc, cannot name a certificate and skips the check, like the tests.
enum EnginePeer {
    static func ownLeafRequirement() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let certificates = (info as? [String: Any])?[kSecCodeInfoCertificates as String]
                as? [SecCertificate],
            let leaf = certificates.first
        else { return nil }
        let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
        return "certificate leaf = H\"" + digest.map { String(format: "%02X", $0) }.joined() + "\""
    }
    static func trusted(_ fd: Int32) -> Bool {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
            length == socklen_t(MemoryLayout<audit_token_t>.size),
            token.val.1 == getuid()  // audit token layout: val.1 is the effective uid
        else { return false }
        // Same user always; a development build without a certificate cannot pin the signer.
        guard let leaf = ownLeafRequirement() else {
            return !Config.paths.isProtectedInstall()
        }
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        var guest: SecCode?
        var requirement: SecRequirement?
        guard
            SecCodeCopyGuestWithAttributes(
                nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &guest) == errSecSuccess,
            let guest,
            SecRequirementCreateWithString(
                "identifier \"faceid\" and \(leaf)" as CFString, [], &requirement) == errSecSuccess,
            let requirement
        else { return false }
        // A signed development copy talks to its own engine, wherever both are.
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
            && (!Config.paths.isProtectedInstall() || EngineLocation.installed(guest))
    }
}
