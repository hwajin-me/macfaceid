// Privileged installation of the PAM rules and the authorization plugin.
// Shared by `mugshotctl`, the SMAppService helper and the package's binary
// pre/postinstall. No shell script runs at any point.
import CryptoKit
import Darwin.membership
import Foundation
import Security

struct InstallerPaths {
    var pamDir = "/etc/pam.d"
    var moduleDir = "/usr/local/lib/pam"
    var pluginDir = "/Library/Security/SecurityAgentPlugins"
    var stateDir = "/Library/Application Support/Mugshot"
    /// Directory holding pam/pam_faceid.so and authorization/MugshotAuth.bundle.
    var resources: URL

    var sealPath: URL { URL(fileURLWithPath: stateDir).appendingPathComponent("enrollment-seal.plist") }
    var backupFile: URL { URL(fileURLWithPath: stateDir).appendingPathComponent("authorization-backup.plist") }
    var pluginBundle: URL {
        URL(fileURLWithPath: pluginDir).appendingPathComponent("\(AuthorizationRules.pluginName).bundle")
    }

    /// Resources next to the running binary: Contents/Resources inside the app,
    /// or the package's scripts directory for pre/postinstall.
    static func forRunningBinary() -> InstallerPaths {
        let executable = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
            .resolvingSymlinksInPath()
        let folder = executable.deletingLastPathComponent()
        let appResources = folder.deletingLastPathComponent().appendingPathComponent("Resources")
        let inApp = folder.lastPathComponent == "MacOS"
            && FileManager.default.fileExists(atPath: appResources.appendingPathComponent("pam").path)
        return InstallerPaths(resources: inApp ? appResources : folder)
    }
}

final class InstallReport {
    private(set) var lines: [String] = []
    private(set) var ok = true
    func append(_ step: InstallReport) {
        lines += step.lines
        ok = ok && step.ok
    }
    func note(_ s: String) { lines.append(s) }
    func warn(_ s: String) { lines.append("warning: " + s) }
    func fail(_ s: String) { lines.append("error: " + s); ok = false }
    var text: String { (lines + [ok ? "OK" : "FAILED"]).joined(separator: "\n") }
}

enum SystemInstaller {
    static var isRoot: Bool { geteuid() == 0 }

    static let sealRight = "us.myong.mugshot.seal"
    private static let sealQueue = DispatchQueue(label: "us.myong.mugshot.seal.write")

    static func prepareSealRight() -> OSStatus {
        if let current = rightDefinition(sealRight), current["class"] as? String == "rule",
           current["rule"] as? [String] == ["authenticate-admin-nonshared"],
           current["shared"] as? Bool == false { return errAuthorizationSuccess }
        return setRight(sealRight, ["class": "rule", "rule": ["authenticate-admin-nonshared"],
                            "shared": false, "comment": "Confirm Mugshot enrollment and threshold"])
    }

    static let peerKeyMissing = "peer approval requires a paired Mac: pair it in Mugshot or run sudo mugshotctl seal --peer-key <key>"

    /// Removes the right that confirms seals. Only a full uninstall calls this.
    static func removeSealRight() { removeRight(sealRight) }

    /// `peerKey`: nil keeps the sealed key, "" forgets it (like `camera`), otherwise a
    /// base64 Ed25519 public key. A peer requirement without a key would leave the
    /// engine unsealed, so it is refused here rather than written.
    static func seal(uid: uid_t, threshold: Double, liveness: Bool, peerRequired: Bool, peerKey: String? = nil, requesterKey: String? = nil, camera: String? = nil, backupCamera: String? = nil, limits: [String: Int]? = nil, expectedSHA256: String? = nil, carryOver: Bool = false, report: InstallReport) {
        sealQueue.sync {
            guard isRoot, uid != 0, threshold.isFinite, let pw = getpwuid(uid) else {
                return report.fail("invalid seal user or threshold")
            }
            if let peerKey, !peerKey.isEmpty, !SealEntry.isValidPeerKey(peerKey) { return report.fail("invalid peer key") }
            if let requesterKey, !SealEntry.isValidPeerKey(requesterKey) { return report.fail("invalid requester key") }
            let home = String(cString: pw.pointee.pw_dir)
            let fd = open(home + "/Library/Application Support/faceid/embeddings.npy", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return report.fail("cannot open enrollment") }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == uid, info.st_size > 0, info.st_size <= 8 * 1024 * 1024 else {
                return report.fail("unsafe enrollment file")
            }
            var bytes = Data(), buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n == 0 { break }
                guard n > 0, bytes.count + n <= 8 * 1024 * 1024 else { return report.fail("cannot read enrollment") }
                bytes.append(contentsOf: buffer.prefix(n))
            }
            var after = stat()
            guard fstat(fd, &after) == 0, after.st_size == info.st_size,
                  bytes.count == Int(info.st_size),
                  after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
                  after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                  after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else {
                return report.fail("enrollment changed while sealing")
            }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            if let expectedSHA256, expectedSHA256 != digest { return report.fail("enrollment changed while authorizing") }
            let paths = InstallerPaths.forRunningBinary()
            do {
                try FileManager.default.createDirectory(atPath: paths.stateDir, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o755, .ownerAccountID: 0, .groupOwnerAccountID: 0])
                var dir = stat()
                guard lstat(paths.stateDir, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR,
                      dir.st_uid == 0, dir.st_mode & 0o022 == 0 else {   // root-owned, nobody else writes
                    return report.fail("unsafe seal directory")
                }
                let directoryFD = open(paths.stateDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard directoryFD >= 0 else { return report.fail("cannot lock seal directory") }
                defer { close(directoryFD) }
                guard flock(directoryFD, LOCK_EX) == 0 else { return report.fail("cannot lock seal directory") }
                defer { flock(directoryFD, LOCK_UN) }
                sweep(paths.stateDir)
                var entries: [String: Any] = [:]
                if FileManager.default.fileExists(atPath: paths.sealPath.path) {
                    var existingInfo = stat()
                    guard lstat(paths.sealPath.path, &existingInfo) == 0,
                          existingInfo.st_mode & S_IFMT == S_IFREG, existingInfo.st_uid == 0 else { return report.fail("unsafe existing seal") }
                    // Never drop other users' seals because this one cannot be read.
                    guard existingInfo.st_size <= 8 * 1024 * 1024, let data = try? Data(contentsOf: paths.sealPath),
                          let existing = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
                        return report.fail("unreadable existing seal")
                    }
                    entries = existing
                }
                let previous = entries[String(uid)] as? [String: Any] ?? [:]
                var entry: [String: Any]
                do {
                    entry = try SealEntry.make(
                        sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                        threshold: threshold, liveness: liveness, peerRequired: peerRequired,
                        peerKey: peerKey, camera: camera, backupCamera: backupCamera, limits: limits, previous: previous, carryOver: carryOver)
                } catch SealEntry.Failure.peerKeyMissing {
                    return report.fail(peerKeyMissing)
                } catch {
                    return report.fail("invalid seal options")
                }
                let localKey = requesterKey ?? previous["requesterKey"] as? String
                if let localKey, SealEntry.isValidPeerKey(localKey) { entry["requesterKey"] = localKey }
                if peerRequired && entry["requesterKey"] == nil {
                    // An upgrade keeps the seal (the engine refuses peer approvals until the
                    // app reseals with its key); an explicit seal must name it.
                    if carryOver {
                        report.warn("peer approval stays off until the app reseals with this Mac's requester key")
                    } else {
                        return report.fail("peer approval requires this Mac's requester key; reseal with --requester-key")
                    }
                }
                entries[String(uid)] = entry
                let data = try PropertyListSerialization.data(fromPropertyList: entries, format: .xml, options: 0)
                var template = Array((paths.stateDir + "/.seal.XXXXXX").utf8CString)
                let output = mkstemp(&template)
                guard output >= 0 else { return report.fail("cannot stage seal") }
                let temp = String(cString: template)
                defer { close(output); unlink(temp) }
                // Read by root and by each sealed account, whose app and engine need it. Nobody else:
                // it can hold a trackpad pattern.
                guard fchmod(output, 0o600) == 0, fchown(output, 0, 0) == 0,
                      allowReading(output, by: entries.keys.compactMap(uid_t.init)) else { return report.fail("cannot secure seal") }
                let written = data.withUnsafeBytes { writeAll(output, bytes: $0.baseAddress, count: $0.count) }
                guard written, fsync(output) == 0, rename(temp, paths.sealPath.path) == 0, fsync(directoryFD) == 0 else {
                    return report.fail("cannot publish seal")
                }
                report.note("enrollment sealed")
            } catch { report.fail(error.localizedDescription) }
        }
    }

    // MARK: file helpers

    /// Staging files of a writer that was killed before its rename.
    static func sweep(_ directory: String, now: Date = Date()) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        where name.hasPrefix(".seal.") || name.hasPrefix(".failures.") {
            var info = stat()
            guard lstat(directory + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 3600 else { continue }
            unlink(directory + "/" + name)
        }
    }

    /// Lets these accounts read an open file that its mode keeps closed.
    static func allowReading(_ fd: Int32, by accounts: [uid_t]) -> Bool {
        var list = acl_init(Int32(accounts.count))
        guard list != nil else { return false }
        defer { acl_free(UnsafeMutableRawPointer(list!)) }
        for uid in accounts {
            var entry: acl_entry_t?, permissions: acl_permset_t?
            var id = [UInt8](repeating: 0, count: 16)
            guard mbr_uid_to_uuid(uid, &id) == 0,
                  acl_create_entry(&list, &entry) == 0, let entry,
                  acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0, acl_set_qualifier(entry, id) == 0,
                  acl_get_permset(entry, &permissions) == 0, let permissions,
                  acl_clear_perms(permissions) == 0, acl_add_perm(permissions, ACL_READ_DATA) == 0,
                  acl_set_permset(entry, permissions) == 0 else { return false }
        }
        return acl_set_fd_np(fd, list, ACL_TYPE_EXTENDED) == 0
    }

    static func writeAll(_ fd: Int32, bytes: UnsafeRawPointer?, count: Int) -> Bool {
        guard count >= 0 else { return false }
        guard count > 0 else { return true }
        guard let bytes else { return false }
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, bytes.advanced(by: offset), count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }

    private static func read(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// An unreadable PAM profile is never treated as clean when removing the module.
    static func pamStillReferencesModule(_ paths: InstallerPaths) -> Bool {
        ["sudo", "sudo_local", "screensaver"].contains { name in
            let path = (paths.pamDir as NSString).appendingPathComponent(name)
            var info = stat()
            guard lstat(path, &info) == 0 else { return errno != ENOENT }
            guard let text = read(path) else { return true }
            return PAMConfig.containsFaceIDRule(text)
        }
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    /// Atomic replacement first: a sibling temp file, fsync, rename. A crash or reboot then leaves
    /// either the old or the new profile, never an empty one. Only if the rename is refused (SIP
    /// or a protected file) does it fall back to the in-place write below.
    private static func writeInPlace(_ text: String, to path: String, mode: mode_t,
                                     makeWritable: Bool = false) throws {
        var current = stat()
        let exists = lstat(path, &current) == 0
        // Same permission as an in-place write: a file we may not write is not replaced either.
        if !exists || ((current.st_mode & S_IFMT) == S_IFREG && current.st_nlink == 1 && (access(path, W_OK) == 0 || makeWritable)) {
            let data = Data(text.utf8)
            let directory = (path as NSString).deletingLastPathComponent
            var template = Array((directory + "/.mugshot-pam.XXXXXX").utf8CString)
            let fd = mkstemp(&template)
            if fd >= 0 {
                let temp = String(cString: template)
                let written = data.withUnsafeBytes { buffer -> Bool in
                    var offset = 0
                    while offset < buffer.count {
                        let n = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                        if n <= 0 { return false }
                        offset += n
                    }
                    return true
                }
                let owned = !isRoot || fchown(fd, 0, 0) == 0
                let ok = written && owned && fchmod(fd, mode) == 0 && fsync(fd) == 0
                close(fd)
                if ok, rename(temp, path) == 0 {
                    let dirFD = open(directory, O_RDONLY | O_DIRECTORY)
                    if dirFD >= 0 { fsync(dirFD); close(dirFD) }
                    guard FileManager.default.contents(atPath: path) == data else { throw POSIXError(.EIO) }
                    return
                }
                unlink(temp)
            }
        }
        try writeInPlaceFallback(text, to: path, mode: mode, makeWritable: makeWritable)
    }

    /// In-place write (truncate + write, no rename): SIP may refuse a rename over
    /// /etc/pam.d/sudo, and a half-done swap would cost the user sudo. The file is
    /// opened without following links, must be a regular file, and is read back:
    /// callers restore the original when this throws.
    private static func writeInPlaceFallback(_ text: String, to path: String, mode: mode_t,
                                             makeWritable: Bool = false) throws {
        let data = Data(text.utf8)
        let fd = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            close(fd)
            throw POSIXError(.EPERM)
        }
        if makeWritable { fchmod(fd, 0o644) }
        defer {
            if isRoot { fchown(fd, 0, 0) }
            fchmod(fd, mode)
            close(fd)
        }
        guard ftruncate(fd, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let written = data.withUnsafeBytes { buffer -> Int in
            var offset = 0
            while offset < buffer.count {
                let n = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n <= 0 { return -1 }
                offset += n
            }
            return offset
        }
        guard written == data.count, fsync(fd) == 0 else { throw POSIXError(.EIO) }
        guard FileManager.default.contents(atPath: path) == data else { throw POSIXError(.EIO) }
    }

    /// Every existing ancestor of a root-installed code directory must be owned by root
    /// and not writable by group or others; otherwise a user could swap the code that
    /// sudo or authd later loads. Missing directories are created root:wheel 0755.
    /// Any "allow" ACL entry could grant another account write or delete rights that the
    /// POSIX mode does not show; refuse such directories outright.
    private static func hasAllowACL(_ path: String) -> Bool {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var id = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, id, &entry) == 0, let current = entry {
            var tag = acl_tag_t(rawValue: 0)
            if acl_get_tag_type(current, &tag) == 0, tag == ACL_EXTENDED_ALLOW { return true }
            id = ACL_NEXT_ENTRY.rawValue
        }
        return false
    }

    private static var wheelIsRootOnly: Bool {
        guard let group = getgrgid(0) else { return false }
        var member = group.pointee.gr_mem
        while let name = member?.pointee {
            if String(cString: name) != "root" { return false }
            member = member?.advanced(by: 1)
        }
        return true
    }

    /// Read-only form of prepareTrustedDirectory: the directory and every ancestor exist, are
    /// root-owned and nobody else can write them. A folder that later changed hands (e.g. a
    /// package manager took /usr/local/lib) must not receive a module the guard restores.
    static func isTrustedDirectory(_ path: String) -> Bool {
        var current = ""
        for component in URL(fileURLWithPath: path).standardized.pathComponents {
            current = current.isEmpty ? component : (current as NSString).appendingPathComponent(component)
            var info = stat()
            guard lstat(current, &info) == 0 else { return false }
            let groupWritable = info.st_mode & 0o020 != 0 && !(info.st_gid == 0 && wheelIsRootOnly)
            guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == 0, info.st_mode & 0o002 == 0,
                  !groupWritable, !hasAllowACL(current) else { return false }
        }
        return true
    }

    static func prepareTrustedDirectory(_ path: String) throws {
        guard isRoot else {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return
        }
        var current = ""
        for component in URL(fileURLWithPath: path).standardized.pathComponents {
            current = current.isEmpty ? component : (current as NSString).appendingPathComponent(component)
            var info = stat()
            if lstat(current, &info) != 0 {
                guard mkdir(current, 0o755) == 0, chown(current, 0, 0) == 0, lstat(current, &info) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            // Group-writable is fine only for wheel (gid 0), whose sole member is root
            // (/usr/local/lib ships as root:wheel 0775).
            let groupWritable = info.st_mode & 0o020 != 0 && !(info.st_gid == 0 && wheelIsRootOnly)
            guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == 0, info.st_mode & 0o002 == 0,
                  !groupWritable, !hasAllowACL(current) else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [
                    NSLocalizedDescriptionKey: "\(current) must be a root-owned directory not writable by others"])
            }
        }
    }

    /// One-time byte-for-byte backup: the first copy is the original Apple file.
    private static func backupOnce(_ path: String, to backup: String) -> Bool {
        if FileManager.default.fileExists(atPath: backup) { return true }
        return (try? FileManager.default.copyItem(atPath: path, toPath: backup)) != nil
    }

    /// Capture only this component's files; rollback never invokes another component's uninstall.
    private struct FileSnapshot {
        let path: String
        let bytes: Data?
        let attributes: [FileAttributeKey: Any]?
        init(_ path: String) throws {
            self.path = path
            if FileManager.default.fileExists(atPath: path) {
                attributes = try FileManager.default.attributesOfItem(atPath: path)
                guard attributes?[.type] as? FileAttributeType == .typeRegular else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            } else { bytes = nil; attributes = nil }
        }
        func restore() throws {
            let fm = FileManager.default
            guard let bytes else {
                if fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
                return
            }
            if fm.contents(atPath: path) != bytes {
                if path.contains("/pam_faceid.so") || path.hasSuffix(".plist") || String(data: bytes, encoding: .utf8) == nil {
                    try bytes.write(to: URL(fileURLWithPath: path), options: .atomic)
                } else {
                    guard let text = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
                    try SystemInstaller.writeInPlace(text, to: path, mode: 0o644, makeWritable: true)
                }
            }
            if let attributes {
                let current = try fm.attributesOfItem(atPath: path)
                let changed = attributes.filter { key, value in
                    [.posixPermissions, .ownerAccountID, .groupOwnerAccountID].contains(key)
                        && current[key] as? NSNumber != value as? NSNumber
                }
                if !changed.isEmpty { try fm.setAttributes(changed, ofItemAtPath: path) }
            }
        }
    }

    // MARK: sudo + screensaver PAM

    // Serialize the helper, CLI and package without leaving a lock file behind.
    private static func lockPAM(_ paths: InstallerPaths, report: InstallReport) -> Int32? {
        let fd = open(paths.pamDir, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            report.fail("PAM directory unavailable or another update is running; retry")
            return nil
        }
        return fd
    }

    // Only files bearing our staging names and owned by the installer are disposable.
    private static func cleanPAMStaging(_ paths: InstallerPaths, report: InstallReport) {
        do {
            var candidates = [(paths.moduleDir as NSString).appendingPathComponent("pam_faceid.so.new")]
            for name in try FileManager.default.contentsOfDirectory(atPath: paths.pamDir) where PAMConfig.isStagingFile(name) {
                candidates.append((paths.pamDir as NSString).appendingPathComponent(name))
            }
            for path in candidates {
                var info = stat()
                if lstat(path, &info) != 0 && errno == ENOENT { continue }
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
                      unlink(path) == 0 else { report.fail("could not safely remove staged file: \(path)"); continue }
            }
        } catch { report.fail("could not inspect PAM staging files: \(error.localizedDescription)") }
    }

    static func setReattachFirst(_ enabled: Bool, paths: InstallerPaths, report: InstallReport) {
        guard let lock = lockPAM(paths, report: report) else { return }
        defer { close(lock) }
        let path = (paths.pamDir as NSString).appendingPathComponent("sudo_local")
        do {
            let snapshot = try FileSnapshot(path)
            guard let bytes = snapshot.bytes, let text = String(data: bytes, encoding: .utf8),
                  PAMConfig.lines(text).filter(PAMConfig.referencesFaceIDModule) == [PAMConfig.sudoLine] else {
                return report.fail("Expected one managed Mugshot rule in sudo_local")
            }
            let updated = PAMConfig.installSudoLocal(text, preferReattach: enabled)
            guard updated != text else { return }
            do { try writeInPlace(updated, to: path, mode: 0o644) }
            catch {
                let writeError = error
                do { try snapshot.restore() }
                catch { report.fail("Could not restore sudo_local: \(error.localizedDescription)") }
                throw writeError
            }
        } catch { report.fail("Could not update sudo_local: \(error.localizedDescription)") }
    }

    /// Settings › Diagnostics: Touch ID for sudo, when neither sudo file has it.
    static func enableTouchID(_ paths: InstallerPaths, report: InstallReport) {
        guard let lock = lockPAM(paths, report: report) else { return }
        defer { close(lock) }
        guard let sudo = read((paths.pamDir as NSString).appendingPathComponent("sudo")) else {
            return report.fail("missing or unreadable sudo profile")
        }
        guard !PAMConfig.hasTouchID(sudo) else { return }
        // Without the include, sudo never reads the file changed here.
        guard PAMConfig.hasSudoLocalInclude(sudo) else {
            return report.fail("sudo does not read sudo_local; no changes made")
        }
        let path = (paths.pamDir as NSString).appendingPathComponent("sudo_local")
        do {
            let snapshot = try FileSnapshot(path)
            var text: String?
            if let bytes = snapshot.bytes {
                guard let decoded = String(data: bytes, encoding: .utf8) else {
                    return report.fail("sudo_local is not readable text; no changes made")
                }
                text = decoded
            }
            guard let updated = PAMConfig.addTouchID(text) else { return }
            do { try writeInPlace(updated, to: path, mode: 0o644) }
            catch {
                let writeError = error
                do { try snapshot.restore() }
                catch { report.fail("Could not restore sudo_local: \(error.localizedDescription)") }
                throw writeError
            }
        } catch { report.fail("Could not update sudo_local: \(error.localizedDescription)") }
    }

    static func installSudo(_ paths: InstallerPaths, report: InstallReport) {
        guard let lock = lockPAM(paths, report: report) else { return }
        defer { close(lock) }
        let sudo = (paths.pamDir as NSString).appendingPathComponent("sudo")
        guard let original = read(sudo) else { return report.fail("missing or unreadable sudo profile") }
        guard PAMConfig.hasSudoLocalInclude(original) || PAMConfig.addSudoLocalInclude(original) != nil else {
            return report.fail("sudo has an unexpected layout; no changes made")
        }
        let source = paths.resources.appendingPathComponent("pam/pam_faceid.so").path
        guard isRegularFile(source) else { return report.fail("missing PAM module: \(source)") }
        let fm = FileManager.default
        let module = (paths.moduleDir as NSString).appendingPathComponent("pam_faceid.so")
        let snapshots: [FileSnapshot]
        do {
            snapshots = try ([module] + ["sudo_local", "sudo", "screensaver", "sudo.bak-faceid", "screensaver.bak-faceid"].map {
                (paths.pamDir as NSString).appendingPathComponent($0)
            }).map { try FileSnapshot($0) }
        } catch { return report.fail("cannot snapshot PAM installation: \(error)") }
        let sudoLocal = (paths.pamDir as NSString).appendingPathComponent("sudo_local")
        let localBytes = snapshots.first { $0.path == sudoLocal }?.bytes
        let previousSudoLocal = localBytes.flatMap { String(data: $0, encoding: .utf8) }
        guard localBytes == nil || previousSudoLocal != nil else {
            return report.fail("sudo_local is not UTF-8; no changes made")
        }
        var committed = false
        var changed = false
        var wroteLocal = false
        var wroteSudo = false
        defer {
            if changed && !committed {
                var profilesRestored = true
                for snapshot in snapshots.reversed() {
                    if snapshot.path == sudoLocal && !wroteLocal { continue }
                    if snapshot.path == sudo && !wroteSudo { continue }
                    if snapshot.path == module && !profilesRestored {
                        report.fail("PAM module kept because profile rollback failed")
                        continue
                    }
                    do { try snapshot.restore() }
                    catch { profilesRestored = false; report.fail("could not roll back \(snapshot.path): \(error)") }
                }
            }
        }
        do {
            try prepareTrustedDirectory(paths.moduleDir)
            let staged = module + ".new"
            defer { try? fm.removeItem(atPath: staged) }
            try? fm.removeItem(atPath: staged)
            try fm.copyItem(atPath: source, toPath: staged)
            // sudo loads this module as root. The check runs on the root-owned staged
            // copy, so swapping the source after verification cannot slip code in.
            guard isRegularFile(staged) else { throw POSIXError(.EINVAL) }
            if isRoot { chown(staged, 0, 0) }
            chmod(staged, 0o644)
            if isRoot && !bundleMatchesOwnSigner(URL(fileURLWithPath: staged)) {
                try? fm.removeItem(atPath: staged)
                return report.fail("the PAM module is not signed with Mugshot's certificate")
            }
            guard rename(staged, module) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            changed = true
        } catch {
            return report.fail("could not install \(module): \(error.localizedDescription)")
        }

        guard fm.contents(atPath: sudoLocal) == localBytes else {
            return report.fail("sudo_local changed during installation; retry")
        }
        let updatedSudoLocal = PAMConfig.installSudoLocal(previousSudoLocal)
        if updatedSudoLocal != previousSudoLocal {
            wroteLocal = true
            do { try writeInPlace(updatedSudoLocal, to: sudoLocal, mode: 0o644) }
            catch { return report.fail("could not write \(sudoLocal): \(error.localizedDescription)") }
        }

        // sudo reads sudo_local only through this include (missing on some 15.x systems).
        guard read(sudo) == original else { return report.fail("sudo profile changed during installation") }
        if let updated = PAMConfig.addSudoLocalInclude(original) {
            guard backupOnce(sudo, to: sudo + ".bak-faceid") else { return report.fail("cannot back up sudo") }
            wroteSudo = true
            do { try writeInPlace(updated, to: sudo, mode: 0o444, makeWritable: true) }
            catch { return report.fail("could not add sudo_local include to sudo") }
        }
        guard let current = read(sudo), PAMConfig.hasSudoLocalInclude(current) else {
            return report.fail("sudo_local include not installed")
        }
        if let restored = PAMConfig.restoreTouchID(current, onlyTouchID: true) {
            wroteSudo = true
            do { try writeInPlace(restored, to: sudo, mode: 0o444, makeWritable: true) }
            catch { return report.fail("could not restore Touch ID in sudo") }
        }

        installScreensaverRule(paths, report: report)
        guard report.ok else { return }
        report.note("sudo: Face ID enabled (password and Touch ID remain)")
        if Guard.anyHook(paths) { Guard.ensure(paths, report: report) }
        committed = report.ok
    }

    private static func installScreensaverRule(_ paths: InstallerPaths, report: InstallReport) {
        let pam = (paths.pamDir as NSString).appendingPathComponent("screensaver")
        guard let original = read(pam) else {
            return report.warn("\(pam) is missing; screensaver Face ID not installed")
        }
        guard backupOnce(pam, to: pam + ".bak-faceid") else {
            return report.warn("could not back up \(pam); screensaver Face ID not installed")
        }
        guard let updated = PAMConfig.installScreensaverRule(original) else {
            return report.warn("\(pam) has an unexpected layout; left untouched")
        }
        guard updated != original else { return }
        do { try writeInPlace(updated, to: pam, mode: 0o644) }
        catch { report.fail("could not write \(pam): \(error.localizedDescription)") }
    }

    static func uninstallSudo(_ paths: InstallerPaths, report parent: InstallReport, retainTool: Bool = false) {
        let report = InstallReport()
        defer { parent.append(report) }
        guard let lock = lockPAM(paths, report: report) else { return }
        defer { close(lock) }
        // OpenPAM fails a whole stack when a listed module is missing, so the module
        // is deleted only after every profile that may name it is verified clean.
        var profilesClean = true
        let sudoLocal = (paths.pamDir as NSString).appendingPathComponent("sudo_local")
        if let text = read(sudoLocal), PAMConfig.containsFaceIDRule(text) {
            let cleaned = PAMConfig.uninstallSudoLocal(text)
            if cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Nothing else lived there: macOS ships without sudo_local and its include
                // tolerates the missing file, so leave the system as it came.
                if unlink(sudoLocal) != 0 {
                    do { try writeInPlace(cleaned, to: sudoLocal, mode: 0o644) }
                    catch { profilesClean = false; report.fail("could not write \(sudoLocal)") }
                }
            } else {
                do { try writeInPlace(cleaned, to: sudoLocal, mode: 0o644) }
                catch { profilesClean = false; report.fail("could not write \(sudoLocal)") }
            }
        }

        let screensaver = (paths.pamDir as NSString).appendingPathComponent("screensaver")
        if let text = read(screensaver), PAMConfig.containsFaceIDRule(text) {
            if let cleaned = PAMConfig.uninstallScreensaverRule(text) {
                // Byte-identical restore: the copy taken before install, when it differs from the
                // cleaned file only by line endings or blank lines.
                let backup = read(screensaver + ".bak-faceid")
                let updated = backup.map { PAMConfig.lines($0).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                    == PAMConfig.lines(cleaned).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty } } == true
                    ? backup! : cleaned
                do { try writeInPlace(updated, to: screensaver, mode: 0o644) }
                catch {
                    try? writeInPlace(text, to: screensaver, mode: 0o644)
                    profilesClean = false
                    report.fail("could not write \(screensaver); left unchanged")
                }
            } else {
                profilesClean = false
                report.fail("\(screensaver) has an unexpected layout; left untouched")
            }
        }
        let sudo = (paths.pamDir as NSString).appendingPathComponent("sudo")
        if let text = read(sudo), PAMConfig.lines(text).contains(where: { $0.hasPrefix(PAMConfig.disabledTouchIDMarker) }) {
            guard let restored = PAMConfig.restoreTouchID(text, onlyTouchID: false) else {
                return report.fail("could not safely restore the legacy sudo rules")
            }
            do { try writeInPlace(restored, to: sudo, mode: 0o444, makeWritable: true) }
            catch {
                if read(sudo) != text { try? writeInPlace(text, to: sudo, mode: 0o444, makeWritable: true) }
                return report.fail("could not restore pam_tid.so in sudo; module kept for retry")
            }
        }
        // The include Mugshot added on an older macOS: only once sudo_local is gone, so no rule a
        // user put there afterwards is cut off.
        let sudoBackup = sudo + ".bak-faceid"
        if !FileManager.default.fileExists(atPath: sudoLocal), let current = read(sudo), let backup = read(sudoBackup),
           PAMConfig.onlyAddedInclude(current: current, backup: backup) {
            do {
                try writeInPlace(backup, to: sudo, mode: 0o444, makeWritable: true)
                try? FileManager.default.removeItem(atPath: sudoBackup)
                report.note("\(sudo) restored as it was before Mugshot")
            } catch { report.warn("could not restore \(sudo); its sudo_local include is harmless") }
        }
        if pamStillReferencesModule(paths) { profilesClean = false }
        guard profilesClean else {
            return report.fail("PAM removal incomplete; pam_faceid.so kept because a profile may still reference it")
        }
        let module = (paths.moduleDir as NSString).appendingPathComponent("pam_faceid.so")
        cleanPAMStaging(paths, report: report)
        guard report.ok else { return }
        if unlink(module) != 0 && errno != ENOENT {
            return report.fail("could not remove \(module): \(String(cString: strerror(errno)))")
        }
        // The seal stays: lock-screen unlock still verifies against it. Only a full
        // uninstall (finishUninstall, FullUninstaller) removes the state directory.
        report.note("sudo: Face ID removed")
        Guard.removeIfUnused(paths, retainTool: retainTool)
    }

    // MARK: code identity

    /// `certificate leaf = H"…"` of the running binary, or nil when ad hoc signed.
    static func ownLeafRequirement() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certificates = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { return nil }
        let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data)
        return "certificate leaf = H\"" + digest.map { String(format: "%02X", $0) }.joined() + "\""
    }

    static func bundleMatchesOwnSigner(_ url: URL, identifier: String? = nil) -> Bool {
        guard var leaf = ownLeafRequirement() else { return false }
        if let identifier { leaf = "identifier \"\(identifier)\" and " + leaf }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(leaf as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    // MARK: authorization database

    static func rightDefinition(_ name: String) -> [String: Any]? {
        var definition: CFDictionary?
        guard AuthorizationRightGet(name, &definition) == errAuthorizationSuccess else { return nil }
        return definition as? [String: Any]
    }

    private static func withAuthorization<T>(_ body: (AuthorizationRef) -> T) -> T? {
        var ref: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess, let ref else { return nil }
        defer { AuthorizationFree(ref, []) }
        return body(ref)
    }

    @discardableResult
    private static func setRight(_ name: String, _ definition: [String: Any]) -> OSStatus {
        withAuthorization { AuthorizationRightSet($0, name, definition as CFDictionary, nil, nil, nil) }
            ?? errAuthorizationInternal
    }

    @discardableResult
    private static func removeRight(_ name: String) -> OSStatus {
        withAuthorization { AuthorizationRightRemove($0, name) } ?? errAuthorizationInternal
    }

    /// Evaluates the self-test right without any interaction: proves authd loads the plugin.
    private static func pluginSelftest() -> OSStatus {
        withAuthorization { ref in
            AuthorizationRules.selftestRight.withCString { name -> OSStatus in
                var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
                return withUnsafeMutablePointer(to: &item) { pointer in
                    var rights = AuthorizationRights(count: 1, items: pointer)
                    return AuthorizationCopyRights(ref, &rights, nil, [.extendRights], nil)
                }
            }
        } ?? errAuthorizationInternal
    }

    private static func loadBackup(_ paths: InstallerPaths) -> [String: [String: Any]] {
        guard let data = try? Data(contentsOf: paths.backupFile),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: [String: Any]]
        else { return [:] }
        return plist
    }

    private static func saveBackup(_ backup: [String: [String: Any]], _ paths: InstallerPaths) throws {
        try FileManager.default.createDirectory(atPath: paths.stateDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        // Same rule as the seal: only a root-owned directory nobody else can write holds it.
        var dir = stat()
        guard lstat(paths.stateDir, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR, dir.st_uid == 0 || !isRoot,
              dir.st_mode & 0o022 == 0 else {
            throw NSError(domain: "unsafe state directory", code: 1)
        }
        let data = try PropertyListSerialization.data(fromPropertyList: backup, format: .xml, options: 0)
        try data.write(to: paths.backupFile, options: .atomic)
        chmod(paths.backupFile.path, 0o644)
    }

    private static func installPluginBundle(_ paths: InstallerPaths, report: InstallReport) -> Bool {
        let source = paths.resources.appendingPathComponent("authorization/\(AuthorizationRules.pluginName).bundle")
        guard FileManager.default.fileExists(atPath: source.path) else {
            report.fail("missing authorization plugin: \(source.path)")
            return false
        }
        // The plugin trusts only an engine signed like itself; refuse anything else.
        guard bundleMatchesOwnSigner(source) else {
            report.fail("the authorization plugin is not signed with Mugshot's certificate")
            return false
        }
        let fm = FileManager.default
        let staged = paths.pluginBundle.path + ".new"
        do {
            try prepareTrustedDirectory(paths.pluginDir)
            try? fm.removeItem(atPath: staged)
            try fm.copyItem(at: source, to: URL(fileURLWithPath: staged))
            // Root metadata changes below follow symlinks: a signed plugin has none.
            if let walker = fm.enumerator(atPath: staged) {
                for case let item as String in walker {
                    var info = stat()
                    let path = (staged as NSString).appendingPathComponent(item)
                    guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK else {
                        throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "plugin bundle contains a symbolic link"])
                    }
                }
            }
            if let walker = fm.enumerator(atPath: staged) {
                chown(staged, 0, 0)
                for case let item as String in walker {
                    let path = (staged as NSString).appendingPathComponent(item)
                    chown(path, 0, 0)
                    var info = stat()
                    lstat(path, &info)
                    chmod(path, (info.st_mode & S_IFMT) == S_IFDIR || info.st_mode & 0o111 != 0 ? 0o755 : 0o644)
                }
            }
            guard bundleMatchesOwnSigner(URL(fileURLWithPath: staged)) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "staged plugin failed signature verification"])
            }
            // Wrapped rights depend on the live bundle: swap atomically so there is no
            // instant (even if the process is killed) where the plugin path is missing.
            if fm.fileExists(atPath: paths.pluginBundle.path) {
                guard renamex_np(staged, paths.pluginBundle.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                // `staged` now holds the previous bundle: keep it until the new one
                // passes the self-test, so a failed upgrade can be rolled back.
                let previous = paths.pluginBundle.path + ".previous"
                try? fm.removeItem(atPath: previous)
                if rename(staged, previous) != 0 { try? fm.removeItem(atPath: staged) }
            } else {
                guard rename(staged, paths.pluginBundle.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        } catch {
            try? fm.removeItem(atPath: staged)
            report.fail("could not install the authorization plugin: \(error.localizedDescription)")
            return false
        }
        return true
    }

    /// Rights currently pointing at the face rule (known names plus the backup's).
    static func wrappedRights(_ paths: InstallerPaths) -> [String] {
        let candidates = Set(loadBackup(paths).keys).union(AuthorizationRules.defaultRights)
            .union(AuthorizationRules.legacyRights)
        return candidates.sorted().filter { AuthorizationRules.referencesFaceRight(rightDefinition($0)) }
    }

    private static func anyRightWrapped(_ paths: InstallerPaths) -> Bool { !wrappedRights(paths).isEmpty }

    static func installAuthorization(_ paths: InstallerPaths, rights: [String] = AuthorizationRules.defaultRights,
                                     report: InstallReport) {
        guard isRoot else { return report.fail("run as root: sudo mugshotctl install --authorization") }
        let names = Array(Set(rights + rights.map { AuthorizationRules.originalName(for: $0) }
            + [AuthorizationRules.faceRight, AuthorizationRules.selftestRight]))
        let originals = names.map { ($0, rightDefinition($0)) }
        let backupSnapshot: FileSnapshot
        do { backupSnapshot = try FileSnapshot(paths.backupFile.path) }
        catch { return report.fail("cannot snapshot authorization backup: \(error)") }
        let hadPlugin = FileManager.default.fileExists(atPath: paths.pluginBundle.path)
        var committed = false
        defer {
            if !committed {
                var restored = true
                for (name, definition) in originals {
                    if let definition {
                        if setRight(name, definition) != errAuthorizationSuccess {
                            report.fail("could not roll back \(name)"); restored = false
                        }
                    } else {
                        removeRight(name)
                        if rightDefinition(name) != nil {
                            restored = false; report.fail("could not remove partial right \(name)")
                        }
                    }
                }
                do { try backupSnapshot.restore() }
                catch { report.fail("could not roll back authorization backup: \(error)") }
                let previous = paths.pluginBundle.path + ".previous"
                if FileManager.default.fileExists(atPath: previous) {
                    if renamex_np(previous, paths.pluginBundle.path, UInt32(RENAME_SWAP)) == 0 {
                        try? FileManager.default.removeItem(atPath: previous)
                    } else { report.fail("could not restore previous authorization plugin") }
                } else if !hadPlugin && restored {
                    try? FileManager.default.removeItem(at: paths.pluginBundle)
                }
            }
        }
        guard installPluginBundle(paths, report: report) else { return }

        // Prove the plugin loads before any real right depends on it.
        let setStatus = setRight(AuthorizationRules.selftestRight, AuthorizationRules.selftestDefinition)
        let testStatus = setStatus == errAuthorizationSuccess ? pluginSelftest() : setStatus
        removeRight(AuthorizationRules.selftestRight)
        let previous = paths.pluginBundle.path + ".previous"
        guard testStatus == errAuthorizationSuccess else {
            if FileManager.default.fileExists(atPath: previous),
               renamex_np(previous, paths.pluginBundle.path, UInt32(RENAME_SWAP)) == 0 {
                // Rolled back: wrapped rights keep using the build that worked.
                try? FileManager.default.removeItem(atPath: previous)
                return report.fail("authorization plugin self-test failed (\(testStatus)); previous plugin restored")
            }
            if !anyRightWrapped(paths) { try? FileManager.default.removeItem(at: paths.pluginBundle) }
            return report.fail("authorization plugin self-test failed (\(testStatus)); no right was changed")
        }
        guard setRight(AuthorizationRules.faceRight, AuthorizationRules.faceDefinition) == errAuthorizationSuccess else {
            return report.fail("could not register \(AuthorizationRules.faceRight)")
        }

        var backup = loadBackup(paths)
        var wrapped: [String] = []
        // The shared rule itself is not in `rights` (only its delegators are): read it whenever a
        // delegator is, or every delegator would be skipped as "shared admin rule is unavailable".
        // An exact wrapper on it (an older build) already carries Face ID to every delegator.
        let readsSharedRule = rights.contains(where: AuthorizationRules.sharedAdminRuleRights.contains)
        var sharedDefinition: [String: Any]? = readsSharedRule ? rightDefinition(AuthorizationRules.sharedAdminRight) : nil
        var sharedReady = AuthorizationRules.isExactWrapper(sharedDefinition, for: AuthorizationRules.sharedAdminRight)
        for right in rights {
            let current = rightDefinition(right)
            if sharedReady && AuthorizationRules.sharedRuleCovers(right, sharedDefinition: sharedDefinition) {
                // A wrapper an earlier install gave it goes back to Apple's rule. Recover
                // from the saved copy when the backup entry was lost, and verify before
                // deleting the copy.
                if AuthorizationRules.isWrapper(current, for: right) {
                    let copyName = AuthorizationRules.originalName(for: right)
                    guard let original = backup[right] ??
                        rightDefinition(copyName).map(AuthorizationRules.storedOriginal) else {
                        report.fail("could not restore \(right): original rule is missing")
                        continue
                    }
                    guard setRight(right, original) == errAuthorizationSuccess,
                          let restored = rightDefinition(right),
                          !AuthorizationRules.isWrapper(restored, for: right),
                          !AuthorizationRules.referencesFaceRight(restored) else {
                        report.fail("could not restore \(right)")
                        continue
                    }
                    removeRight(copyName)
                }
                backup.removeValue(forKey: right)
                report.note("skipped \(right): Face ID comes through \(AuthorizationRules.sharedAdminRight)")
                continue
            }
            switch AuthorizationRules.eligibility(right: right, definition: current,
                                                  sharedDefinition: sharedDefinition) {
            case .alreadyWrapped:
                wrapped.append(right)
            case .skip(let reason):
                // A modified wrapper still needs its original for uninstall.
                if !AuthorizationRules.referencesFaceRight(current) { backup.removeValue(forKey: right) }
                report.note("skipped \(right): \(reason)")
            case .wrap:
                guard let current else { continue }
                let original = AuthorizationRules.storedOriginal(current)
                backup[right] = original
                do { try saveBackup(backup, paths) } catch {
                    report.fail("could not save the authorization backup; \(right) left unchanged")
                    continue
                }
                let copyName = AuthorizationRules.originalName(for: right)
                guard setRight(copyName, original) == errAuthorizationSuccess,
                      rightDefinition(copyName) != nil else {
                    backup[right] = nil
                    try? saveBackup(backup, paths)
                    report.warn("\(right) cannot be changed on this Mac; left native")
                    continue
                }
                let status = setRight(right, AuthorizationRules.wrapperDefinition(for: right))
                if status == errAuthorizationSuccess, AuthorizationRules.isWrapper(rightDefinition(right), for: right) {
                    wrapped.append(right)
                    if right == AuthorizationRules.sharedAdminRight {
                        sharedReady = true
                        sharedDefinition = rightDefinition(right)
                    }
                } else {
                    if right == AuthorizationRules.sharedAdminRight { sharedReady = false }
                    let after = rightDefinition(right)
                    if let after, !AuthorizationRules.isWrapper(after, for: right) {
                        removeRight(copyName)
                        backup[right] = nil
                        try? saveBackup(backup, paths)
                        report.warn("\(right) cannot be changed on this Mac (\(status)); left native")
                    } else if setRight(right, original) == errAuthorizationSuccess,
                              let restored = rightDefinition(right),
                              !AuthorizationRules.isWrapper(restored, for: right) {
                        removeRight(copyName)
                        report.warn("could not verify \(right) (\(status)); restored")
                    } else {
                        report.fail("could not restore \(right) (\(status))")
                    }
                }
            }
        }
        do { try saveBackup(backup, paths) }
        catch { report.fail("cannot save authorization backup: \(error)") }
        guard report.ok else { return }
        report.note("authorization: Face ID offered for \(wrapped.count) administrator right(s)")
        if Guard.anyHook(paths) { Guard.ensure(paths, report: report) }
        committed = report.ok
        if committed { try? FileManager.default.removeItem(atPath: previous) }
    }

    static func removePluginFiles(_ paths: InstallerPaths, report: InstallReport) {
        for suffix in ["", ".previous", ".new"] {
            let path = paths.pluginBundle.path + suffix
            do { try FileManager.default.removeItem(atPath: path) }
            catch CocoaError.fileNoSuchFile { }
            catch { report.fail("could not remove \(path): \(error.localizedDescription)"); continue }
            var info = stat()
            if lstat(path, &info) == 0 || errno != ENOENT { report.fail("could not verify removal of \(path)") }
        }
    }

    private static func removeExistingRight(_ name: String, report: InstallReport) {
        guard rightDefinition(name) != nil else { return }
        guard removeRight(name) == errAuthorizationSuccess, rightDefinition(name) == nil else {
            return report.fail("could not remove authorization right \(name)")
        }
    }

    static func uninstallAuthorization(_ paths: InstallerPaths, report parent: InstallReport, retainTool: Bool = false) {
        let report = InstallReport()
        defer { parent.append(report) }
        guard isRoot else { return report.fail("run as root: sudo mugshotctl uninstall --authorization") }
        var backup = loadBackup(paths)
        var candidates = Set(backup.keys).union(AuthorizationRules.defaultRights)
            .union(AuthorizationRules.legacyRights)
        candidates.subtract(AuthorizationRules.forbiddenRights)
        for right in candidates.sorted() {
            let copyName = AuthorizationRules.originalName(for: right)
            let current = rightDefinition(right)
            if AuthorizationRules.referencesFaceRight(current) {
                guard let original = backup[right] ?? rightDefinition(copyName).map(AuthorizationRules.storedOriginal) else {
                    report.fail("no original rule for \(right); left wrapped (plugin kept)")
                    continue
                }
                guard setRight(right, original) == errAuthorizationSuccess,
                      !AuthorizationRules.referencesFaceRight(rightDefinition(right)) else {
                    report.fail("could not restore \(right)")
                    continue
                }
            }
            if !AuthorizationRules.referencesFaceRight(rightDefinition(right)) {
                removeExistingRight(copyName, report: report)
                backup[right] = nil
            }
        }
        if anyRightWrapped(paths) || candidates.contains(where: { AuthorizationRules.referencesFaceRight(rightDefinition($0)) }) {
            try? saveBackup(backup, paths)
            return report.fail("some rights are still wrapped; the plugin stays installed")
        }
        guard report.ok else { return }
        removeExistingRight(AuthorizationRules.faceRight, report: report)
        removeExistingRight(AuthorizationRules.selftestRight, report: report)
        guard report.ok else { return }
        removePluginFiles(paths, report: report)
        guard report.ok else { return }
        do { try FileManager.default.removeItem(at: paths.backupFile) }
        catch CocoaError.fileNoSuchFile { }
        catch { return report.fail("could not remove authorization backup: \(error.localizedDescription)") }
        report.note("authorization: original macOS rules restored")
        Guard.removeIfUnused(paths, retainTool: retainTool)
    }

    // MARK: status

    static func consoleUID() -> uid_t? {
        var info = stat()
        return stat("/dev/console", &info) == 0 && info.st_uid != 0 ? info.st_uid : nil
    }

    static func status(_ paths: InstallerPaths) -> [String: Any] {
        let sudoLocal = read((paths.pamDir as NSString).appendingPathComponent("sudo_local")) ?? ""
        let screensaver = read((paths.pamDir as NSString).appendingPathComponent("screensaver")) ?? ""
        let sudo = read((paths.pamDir as NSString).appendingPathComponent("sudo")) ?? ""
        let wrapped = wrappedRights(paths)
        // Rights Mugshot wrapped before (backup) that are native again: usually a macOS
        // update re-imported Apple's rule. `install` wraps them again.
        let reset = loadBackup(paths).keys.filter { !wrapped.contains($0) }
            .filter { !AuthorizationRules.legacyRights.contains($0) }.sorted()
        let pluginPresent = FileManager.default.fileExists(atPath: paths.pluginBundle.path)
        let pluginSigned = pluginPresent && (ownLeafRequirement() == nil || bundleMatchesOwnSigner(paths.pluginBundle))
        let uid = isRoot ? consoleUID() : (ProcessInfo.processInfo.environment["SUDO_UID"].flatMap(UInt32.init) ?? getuid())
        let seals = (try? Data(contentsOf: paths.sealPath)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        // Sparkle replaces the app (keeping its root owner) but not the copies installed in /usr/local
        // and /Library: report when they no longer match the app's signed copies.
        func same(_ installed: String, _ shipped: URL) -> Bool {
            guard let a = try? Data(contentsOf: URL(fileURLWithPath: installed)),
                  let b = try? Data(contentsOf: shipped) else { return false }
            return SHA256.hash(data: a) == SHA256.hash(data: b)
        }
        let installedModule = (paths.moduleDir as NSString).appendingPathComponent("pam_faceid.so")
        let modulePresent = isRegularFile(installedModule)
        let moduleRequired = [sudo, sudoLocal, screensaver].contains(where: PAMConfig.containsFaceIDRule)
        let moduleCurrent = modulePresent
            ? same(installedModule, paths.resources.appendingPathComponent("pam/pam_faceid.so"))
            : !moduleRequired
        let pluginBinary = "Contents/MacOS/\(AuthorizationRules.pluginName)"
        let pluginCurrent = pluginPresent
            ? same(paths.pluginBundle.appendingPathComponent(pluginBinary).path,
                   paths.resources.appendingPathComponent("authorization/\(AuthorizationRules.pluginName).bundle/\(pluginBinary)"))
            : wrapped.isEmpty
        // Only meaningful when this mugshotctl runs from an app that ships the components.
        let shipsComponents = FileManager.default.fileExists(atPath: paths.resources.appendingPathComponent("pam/pam_faceid.so").path)
        var result: [String: Any] = [
            "enrollmentSealed": uid.map { seals?[String($0)] != nil } ?? false,
            "authorizationPluginSigned": pluginSigned,
            "authorizationRightsReset": reset,
            // Wrapped rights with a missing or invalid plugin cannot fall back natively.
            "authorizationHealthy": wrapped.isEmpty || pluginSigned,
            "sudo": PAMConfig.lines(sudoLocal).contains(where: PAMConfig.isFaceIDRule)
                && PAMConfig.hasSudoLocalInclude(sudo)
                && FileManager.default.fileExists(atPath: (paths.moduleDir as NSString).appendingPathComponent("pam_faceid.so")),
            "screensaver": PAMConfig.lines(screensaver).contains(where: PAMConfig.isFaceIDRule),
            "authorizationPlugin": FileManager.default.fileExists(atPath: paths.pluginBundle.path),
            "authorizationRights": wrapped,
        ]
        // componentsCurrent false: run `sudo mugshotctl install` again (the app offers it).
        if shipsComponents {
            result["pamModuleCurrent"] = moduleCurrent
            result["authorizationPluginCurrent"] = pluginCurrent
            result["componentsCurrent"] = moduleCurrent && pluginCurrent
        }
        return result
    }
}
