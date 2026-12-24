import Darwin
import Foundation

/// Safety net that keeps sudo, the screen-saver prompt and administrator prompts working with
/// the plain macOS password and Touch ID when Mugshot breaks.
///
/// What can actually lock a user out:
/// - a PAM profile that names a missing or foreign pam_faceid.so (OpenPAM then fails the whole
///   stack), and
/// - a wrapped authorization right whose plugin cannot load.
/// A deleted app or a dead engine is harmless: the module and the plugin answer "unavailable"
/// and macOS continues natively.
///
/// The app and its helper cannot watch for this, since deleting the app removes them too. A root
/// LaunchDaemon outside the app runs `mugshot-guard guard` at boot and whenever the app, the PAM
/// module, the plugin or /etc/pam.d change. It repairs the module from a root-owned stashed copy
/// (no Full Disk Access needed for /usr/local), and otherwise only removes Mugshot hooks.
enum Guard {
    static let label = "us.myong.mugshot.guard"
    static let plistPath = "/Library/LaunchDaemons/\(label).plist"
    static let appBundle = "/Applications/Mugshot.app"
    static let appEngine = appBundle + "/Contents/Resources/faceid/faceid"
    static let appTool = appBundle + "/Contents/MacOS/mugshotctl"
    static let logPath = "/Library/Logs/Mugshot-guard.log"

    static func binaryPath(_ paths: InstallerPaths) -> String {
        (paths.stateDir as NSString).appendingPathComponent("mugshot-guard")
    }
    static func stashedModulePath(_ paths: InstallerPaths) -> String {
        (paths.stateDir as NSString).appendingPathComponent("pam_faceid.so.stash")
    }
    static func markerPath(_ paths: InstallerPaths) -> String {
        (paths.stateDir as NSString).appendingPathComponent(".installing")
    }
    static func modulePath(_ paths: InstallerPaths) -> String {
        (paths.moduleDir as NSString).appendingPathComponent("pam_faceid.so")
    }
    /// Only the real system, as root: tests redirect paths and run unprivileged.
    private static func applies(_ paths: InstallerPaths) -> Bool {
        SystemInstaller.isRoot && paths.pamDir == "/etc/pam.d"
    }
    /// True inside the guard's own launchd job.
    private static var runningAsGuard: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label
    }

    // MARK: verified copies

    /// Copies `source` into a root-owned `target` without following links, and keeps it only if
    /// the copy itself (not the source, which may be user-writable) carries Mugshot's signature.
    static func placeVerified(from source: String, to target: String, mode: mode_t) -> Bool {
        let input = open(source, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else { return false }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size < 64 * 1024 * 1024 else { return false }
        let staged = target + ".new"
        unlink(staged)
        let output = open(staged, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: 65536)
        var good = true
        while good {
            let n = read(input, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 { good = errno == EINTR; continue }
            good = buffer.withUnsafeBytes { SystemInstaller.writeAll(output, bytes: $0.baseAddress, count: n) }
        }
        good = good && fchown(output, 0, 0) == 0 && fchmod(output, mode) == 0 && fsync(output) == 0
        close(output)
        guard good, SystemInstaller.bundleMatchesOwnSigner(URL(fileURLWithPath: staged)),
              rename(staged, target) == 0 else {
            unlink(staged)
            return false
        }
        return true
    }

    // MARK: install / remove

    /// Installs or refreshes the guard daemon and the stashed module. Called whenever a hook exists.
    static func ensure(_ paths: InstallerPaths, report: InstallReport) {
        guard applies(paths) else { return }
        do { try SystemInstaller.prepareTrustedDirectory(paths.stateDir) } catch {
            return report.warn("safety guard not installed: unsafe \(paths.stateDir)")
        }
        guard placeVerified(from: appTool, to: binaryPath(paths), mode: 0o755) else {
            return report.warn("safety guard not installed: \(appTool) is missing or not signed like this tool")
        }
        // The copy sudo loads is the reference: stash it so the guard can put it back.
        if FileManager.default.fileExists(atPath: modulePath(paths)),
           !placeVerified(from: modulePath(paths), to: stashedModulePath(paths), mode: 0o644) {
            report.warn("safety guard: could not stash the PAM module")
        }
        let plist: [String: Any] = [
            "Label": label,
            "AssociatedBundleIdentifiers": ["us.myong.mugshot"],
            "ProgramArguments": [binaryPath(paths), "guard"],
            "RunAtLoad": true,
            "WatchPaths": [appBundle, paths.moduleDir, paths.pluginDir, paths.pamDir],
            "ThrottleInterval": 20,
            // Retries once an abandoned install marker expires; each look is a few static checks.
            "StartInterval": 600,
            "ProcessType": "Background",
        ]
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let staged = plistPath + ".new"
            unlink(staged)
            let fd = open(staged, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
            guard fd >= 0 else { return report.warn("safety guard not installed: cannot write \(plistPath)") }
            let written = data.withUnsafeBytes { SystemInstaller.writeAll(fd, bytes: $0.baseAddress, count: data.count) }
            let ok = written && fchown(fd, 0, 0) == 0 && fchmod(fd, 0o644) == 0 && fsync(fd) == 0
            close(fd)
            guard ok, rename(staged, plistPath) == 0 else {
                unlink(staged)
                return report.warn("safety guard not installed: cannot write \(plistPath)")
            }
        } catch {
            return report.warn("safety guard not installed: \(error.localizedDescription)")
        }
        if !runningAsGuard {
            launchctl(["bootout", "system/\(label)"])
            if launchctl(["bootstrap", "system", plistPath]) != 0 {
                report.warn("safety guard written but not loaded; it starts at the next boot")
            }
        }
    }

    /// Removes the guard once no Mugshot hook is left.
    static func removeIfUnused(_ paths: InstallerPaths, retainTool: Bool = false) {
        guard applies(paths), !anyHook(paths) else { return }
        remove(paths, retainTool: retainTool)
    }

    /// Files first: inside its own job, a bootout would stop the guard before it finished.
    static func remove(_ paths: InstallerPaths, retainTool: Bool = false) {
        guard applies(paths) else { return }
        unlink(plistPath)
        if !retainTool { unlink(binaryPath(paths)) }
        unlink(stashedModulePath(paths))
        if runningAsGuard {
            // The job cannot wait for its own bootout (launchd stops it): ask without waiting, so
            // launchd does not keep a loaded job whose plist and binary are gone.
            var pid: pid_t = 0
            let args = ["/bin/launchctl", "bootout", "system/\(label)"]
            var argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            _ = posix_spawn(&pid, args[0], nil, nil, &argv, nil)
        } else {
            launchctl(["bootout", "system/\(label)"])
        }
    }

    // MARK: package installs

    /// Package installs replace the app; the guard must not act during that window.
    static func beginInstall(_ paths: InstallerPaths) {
        guard applies(paths), (try? SystemInstaller.prepareTrustedDirectory(paths.stateDir)) != nil else { return }
        let fd = open(markerPath(paths), O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o644)
        if fd >= 0 { close(fd) }
    }
    /// Clears the marker and asks the guard to look once now that the install is complete.
    static func endInstall(_ paths: InstallerPaths) {
        guard applies(paths) else { return }
        unlink(markerPath(paths))
        if FileManager.default.fileExists(atPath: plistPath) { launchctl(["kickstart", "system/\(label)"]) }
    }
    static func installInProgress(_ paths: InstallerPaths) -> Bool {
        var info = stat()
        guard lstat(markerPath(paths), &info) == 0, info.st_uid == 0, info.st_mode & S_IFMT == S_IFREG else {
            return false
        }
        let age = Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)
        return abs(age) < 15 * 60
    }

    // MARK: check

    struct Health: Equatable {
        var pamHooked: Bool
        var moduleValid: Bool
        var rightsWrapped: Bool
        var pluginValid: Bool
        var appPresent: Bool
        var moduleDirTrusted = true
        var pluginDirTrusted = true
        /// sudo and the screen saver fail outright: the module they name is missing or foreign.
        var pamBroken: Bool { pamHooked && (!moduleValid || !moduleDirTrusted) }
        /// Administrator prompts may not fall back: the plugin cannot be trusted to load.
        var authorizationBroken: Bool { rightsWrapped && (!pluginValid || !pluginDirTrusted) }
        /// Something blocks the native prompts now.
        var blocking: Bool { pamBroken || authorizationBroken }
        /// The app is gone but hooks remain: harmless, cleaned up when possible.
        var orphaned: Bool { !appPresent && (pamHooked || rightsWrapped) }
        var anything: Bool { blocking || orphaned }
    }

    static func anyHook(_ paths: InstallerPaths) -> Bool {
        SystemInstaller.pamStillReferencesModule(paths) || !SystemInstaller.wrappedRights(paths).isEmpty
    }

    static func health(_ paths: InstallerPaths) -> Health {
        let fm = FileManager.default
        return Health(
            pamHooked: SystemInstaller.pamStillReferencesModule(paths),
            moduleValid: fm.fileExists(atPath: modulePath(paths))
                && SystemInstaller.bundleMatchesOwnSigner(URL(fileURLWithPath: modulePath(paths))),
            rightsWrapped: !SystemInstaller.wrappedRights(paths).isEmpty,
            pluginValid: fm.fileExists(atPath: paths.pluginBundle.path)
                && SystemInstaller.bundleMatchesOwnSigner(paths.pluginBundle),
            appPresent: fm.fileExists(atPath: appEngine),
            moduleDirTrusted: SystemInstaller.isTrustedDirectory(paths.moduleDir),
            pluginDirTrusted: SystemInstaller.isTrustedDirectory(paths.pluginDir))
    }

    /// What the daemon runs. Returns the process exit status.
    static func run(_ paths: InstallerPaths, settle: TimeInterval = 20, maxWait: TimeInterval = 120) -> Int32 {
        guard SystemInstaller.isRoot else { return 77 }
        if installInProgress(paths) { return 0 }
        let state0 = health(paths)
        guard state0.anything else { return 0 }
        // A missing module or plugin blocks the native prompts now: repair at once (both live
        // outside the app, so no app swap needs to settle). Only harmless leftovers of a removed
        // app wait: Sparkle swaps by rename and Finder copies the bundle file by file.
        var waited: TimeInterval = 0
        var state = state0
        while settle > 0 && !state.blocking && waited < maxWait {
            Thread.sleep(forTimeInterval: settle)
            waited += settle
            if installInProgress(paths) { return 0 }
            state = health(paths)
            if !(state.orphaned && !state.blocking && FileManager.default.fileExists(atPath: appBundle)) { break }
        }
        guard state.anything else { return 0 }

        let report = InstallReport()
        if state.pamBroken {
            // Putting the signed module back needs no write to /etc/pam.d (Full Disk Access).
            if state.moduleDirTrusted,
               placeVerified(from: stashedModulePath(paths), to: modulePath(paths), mode: 0o644) {
                report.note("PAM module restored from the stashed copy")
            } else {
                SystemInstaller.uninstallSudo(paths, report: report)
            }
        }
        if state.authorizationBroken { SystemInstaller.uninstallAuthorization(paths, report: report) }
        if state.orphaned && !state.blocking {
            // Harmless leftovers of a deleted app: best effort, authorization first.
            if state.rightsWrapped { SystemInstaller.uninstallAuthorization(paths, report: report) }
            if state.pamHooked { SystemInstaller.uninstallSudo(paths, report: report) }
        }
        let after = health(paths)
        if state.orphaned && !state.blocking && !report.ok && !after.blocking && !after.rightsWrapped && after.pamHooked {
            // A background daemon may not edit /etc/pam.d without Full Disk Access. The line left
            // names a valid module that fails over at once (no engine), so sudo and the screen saver
            // keep password and Touch ID; the guard stays to keep that module in place.
            logOnce("app removed: administrator rules restored; PAM line kept (harmless, falls back to the password at once). "
                + "To remove it: sudo \"\(binaryPath(paths))\" uninstall --sudo")
            return 0
        }
        log("acted on \(state): \(report.text.replacingOccurrences(of: "\n", with: " | "))")
        removeIfUnused(paths)
        return report.ok ? 0 : 1
    }

    // MARK: helpers

    @discardableResult private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Appends to a root-owned regular file only; never follows a link an admin may have planted.
    /// Logs a message only when it differs from the last line, so periodic runs stay quiet.
    private static func logOnce(_ message: String) {
        if let file = FileHandle(forReadingAtPath: logPath), let size = try? file.seekToEnd(),
           (try? file.seek(toOffset: size > 4096 ? size - 4096 : 0)) != nil, let data = try? file.readToEnd(),
           let last = String(decoding: data, as: UTF8.self).split(separator: "\n").last,
           last.hasSuffix(message) { return }
        log(message)
    }

    private static func log(_ message: String) {
        NSLog("mugshot-guard: %@", message)
        let fd = open(logPath, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == 0, info.st_nlink == 1 else {
            return
        }
        if info.st_size > 262_144 { ftruncate(fd, 0) }
        let line = Data("\(ISO8601DateFormatter().string(from: Date())) \(message)\n".utf8)
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }
    }
}
