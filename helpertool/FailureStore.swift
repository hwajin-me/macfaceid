import Foundation

/// Counts failed scans for one account in a file only root writes. The engine says what happened,
/// never what the count is.
final class FailureStore: NSObject, MugshotFailureProtocol {
    /// Apart from installs, which can wait for an administrator.
    private static let queue = DispatchQueue(label: "us.myong.mugshot.Helper.failures")
    private let uid: uid_t, busy: (Bool) -> Void
    /// `uid`: of the connection. `busy`: keeps the helper from its idle exit.
    init(uid: uid_t, busy: @escaping (Bool) -> Void) { (self.uid, self.busy) = (uid, busy) }

    func record(_ event: String, scan: String, token: String, withReply reply: @escaping (Bool) -> Void) {
        guard let event = FailureEvent(rawValue: event), UUID(uuidString: scan) != nil, UUID(uuidString: token) != nil else { return reply(false) }
        busy(true)
        Self.queue.async { [uid, busy] in
            let paths = InstallerPaths.forRunningBinary()
            let limits = Self.limits(uid, seal: paths.sealPath)
            reply(limits.map { Self.apply(event, scan: scan, token: token, uid: uid, limits: $0, directory: paths.stateDir) } ?? false)
            busy(false)
        }
    }

    /// nil: this account has no sealed enrollment, so there is nothing to protect and no file to make.
    static func limits(_ uid: uid_t, seal: URL, owner: uid_t = 0) -> SealLimits? {
        var info = stat()
        guard lstat(seal.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == owner, info.st_size <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: seal),
              let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entry = entries[String(uid)] as? [String: Any] else { return nil }
        return SealLimits(entry[SealLimits.key]) ?? SealLimits()
    }

    static func apply(_ event: FailureEvent, scan: String, token: String, uid: uid_t, limits: SealLimits, directory: String, owner: uid_t = 0,
                      now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        var folder = stat()
        guard lstat(directory, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == owner, folder.st_mode & 0o022 == 0
        else { return false }
        let path = FailureRecord.path(uid, in: directory)
        let before = FailureRecord.read(path, owner: owner)
        var state = before?.restored(now) ?? FailureState()
        if state.last == token { return true }
        state.apply(event, scan: scan, now: now, limits: limits)
        state.last = token
        guard let data = FailureRecord.encode(state) else { return false }
        var template = Array((directory + "/.failures.XXXXXX").utf8CString)
        let output = mkstemp(&template)
        guard output >= 0 else { return false }
        let temp = String(cString: template)
        defer { close(output); unlink(temp) }
        // No fsync: a restart of the Mac ends its validity anyway.
        return fchmod(output, 0o600) == 0 && SystemInstaller.allowReading(output, by: [uid])
            && data.withUnsafeBytes { write(output, $0.baseAddress, $0.count) } == data.count && rename(temp, path) == 0
    }
}
