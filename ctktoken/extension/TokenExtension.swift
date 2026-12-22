import CryptoTokenKit
import Foundation
import OpenDirectory
import Security

/// Mugshot's CryptoTokenKit extension: one persistent token with one P-256 identity whose private
/// key stays in this Mac's Secure Enclave. Paired with the account (`mugshotctl token on`), Apple's
/// own sudo and administrator dialogs offer it as a smart card and ask for its "PIN":
///
///   nothing typed           a face match by the engine, made for this one signature
///   the login password      checked by macOS (Open Directory), so the password keeps working even
///                           when the engine, the camera or the whole app is broken
///   anything else           refused; macOS counts it like any wrong password
///
/// No answer is ever reused: each signature consumes its own authentication.

/// The engine's folder in the real home (inside the sandbox, NSHomeDirectory is the container).
enum Paths {
    static let supportDir: String = {
        let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir }.map { String(cString: $0) } ?? "/nonexistent"
        return home + "/Library/Application Support/faceid"
    }()
}

@objc(MugshotTokenDriver)
final class MugshotTokenDriver: TKTokenDriver, TKTokenDriverDelegate {
    override init() {
        super.init()
        delegate = self
    }
    func tokenDriver(_ driver: TKTokenDriver, tokenFor configuration: TKToken.Configuration) throws -> TKToken {
        MugshotToken(tokenDriver: driver, instanceID: configuration.instanceID)
    }
}

final class MugshotToken: TKToken, TKTokenDelegate {
    override init(tokenDriver: TKTokenDriver, instanceID: TKToken.InstanceID) {
        super.init(tokenDriver: tokenDriver, instanceID: instanceID)
        delegate = self
        keychainContents?.fill(with: configuration.keychainItems)
    }
    func createSession(_ token: TKToken) throws -> TKTokenSession { MugshotTokenSession(token: token) }
}

final class MugshotTokenSession: TKTokenSession, TKTokenSessionDelegate {
    enum Grant { case face, password }
    private let lock = NSLock()
    private var grant: (kind: Grant, at: TimeInterval)?

    override init(token: TKToken) {
        super.init(token: token)
        delegate = self
    }

    fileprivate func allow(_ kind: Grant) {
        lock.withLock { grant = (kind, ProcessInfo.processInfo.systemUptime) }
    }
    /// The authentication made for this signature, once, and only right after it was made.
    private func consume() -> Grant? {
        lock.withLock {
            defer { grant = nil }
            guard let grant, ProcessInfo.processInfo.systemUptime - grant.at < 30 else { return nil }
            return grant.kind
        }
    }

    func tokenSession(_ session: TKTokenSession, supports operation: TKTokenOperation,
                      keyObjectID: Any, algorithm: TKTokenKeyAlgorithm) -> Bool {
        operation == .signData && algorithm.isAlgorithm(.ecdsaSignatureDigestX962SHA256)
    }

    func tokenSession(_ session: TKTokenSession, beginAuthFor operation: TKTokenOperation,
                      constraint: Any) throws -> TKTokenAuthOperation {
        PINEntry(session: self)
    }

    func tokenSession(_ session: TKTokenSession, sign dataToSign: Data, keyObjectID: Any,
                      algorithm: TKTokenKeyAlgorithm) throws -> Data {
        guard algorithm.isAlgorithm(.ecdsaSignatureDigestX962SHA256), dataToSign.count == 32,
              let tag = token.configuration.configurationData else { throw TKError(.badParameter) }
        guard let grant = consume() else { throw TKError(.authenticationNeeded) }
        guard let key = TokenKey.find(tag) else { throw TKError(.objectNotFound) }
        if grant == .face, !Self.faceMatches() { throw TKError(.authenticationFailed) }
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureDigestX962SHA256, dataToSign as CFData, nil) else {
            throw TKError(.communicationError)
        }
        return signature as Data
    }

    /// Blocks this token request (never the engine) until the verdict. The time covers a scan plus
    /// the paired-Mac step a seal may require.
    private static func faceMatches() -> Bool {
        final class Verdict: @unchecked Sendable { var ok = false }
        let done = DispatchSemaphore(value: 0), verdict = Verdict()
        EngineRequest().start("VERIFY_TOKEN", timeout: 50) { reply in
            verdict.ok = reply == "OK"
            done.signal()
        }
        done.wait()
        return verdict.ok
    }
}

/// What was typed into Apple's PIN field.
final class PINEntry: TKTokenPasswordAuthOperation {
    private weak var session: MugshotTokenSession?
    init(session: MugshotTokenSession) {
        self.session = session
        super.init()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func finish() throws {
        guard let session else { throw TKError(.canceledByUser) }
        guard let typed = password, !typed.isEmpty else { return session.allow(.face) }
        guard Self.isLoginPassword(typed) else { throw TKError(.authenticationFailed) }
        session.allow(.password)
    }

    private static func isLoginPassword(_ text: String) -> Bool {
        guard let entry = getpwuid(getuid()), let name = entry.pointee.pw_name,
              let node = try? ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication)),
              let record = try? node.record(withRecordType: kODRecordTypeUsers, name: String(cString: name), attributes: nil)
        else { return false }
        return (try? record.verifyPassword(text)) != nil
    }
}
