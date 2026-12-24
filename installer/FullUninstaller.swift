// Complete removal of Mugshot, run as root by `mugshotctl uninstall --all`.
//
// Order matters: the authorization rules are restored first (the only part that can
// block administrator prompts), then PAM, then the helper, user state, package
// receipts and finally the app bundle. Every step is idempotent, so running it again
// after a partial failure finishes the job.
import Foundation

enum FullUninstaller {
    static let appPath = "/Applications/Mugshot.app"
    static let bundleID = "us.myong.mugshot"
    static let helperLabel = "us.myong.mugshot.Helper"
    static let receipts = ["us.myong.mugshot.app", "us.myong.mugshot.sudo"]
    static let legacyAgents = ["com.lorenzo.faceid"]

    /// Per-user locations, relative to the home directory. Removed only with --delete-data.
    static let userDataPaths = [
        "Library/Application Support/faceid",
        "Library/Caches/us.myong.mugshot",
        "Library/HTTPStorages/us.myong.mugshot",
        "Library/Saved Application State/us.myong.mugshot.savedState",
        "Library/Preferences/us.myong.mugshot.plist",
    ]

    struct Options {
        var deleteData = false
        var keepApp = false
    }

    static func run(_ paths: InstallerPaths, options: Options, report: InstallReport) {
        guard SystemInstaller.isRoot else { return report.fail("run as root: sudo mugshotctl uninstall --all") }

        // 0. The token identity, while the app that owns it still exists.
        TokenPairing.disableAll(paths, report: report)
        guard report.ok else { return report.fail("the Face ID token is still paired; nothing else was removed") }

        // 1. Keep the CLI in the state directory for retries until final cleanup.
        SystemInstaller.uninstallAuthorization(paths, report: report, retainTool: true)
        SystemInstaller.uninstallSudo(paths, report: report, retainTool: true)
        let rightsRestored = SystemInstaller.wrappedRights(paths).isEmpty
        if !rightsRestored {
            // The plugin and the app stay so administrator prompts keep working; a later
            // run (after fixing the cause) completes the removal.
            return report.fail("administrator rights are still wrapped; app and plugin kept")
        }
        if SystemInstaller.pamStillReferencesModule(paths) {
            // Same rule for PAM: keep everything until the profiles are clean.
            return report.fail("a PAM profile still uses Face ID; app and module kept")
        }
        guard report.ok else { return report.fail("system component removal incomplete; app kept") }
        // No hook left: the safety guard has nothing to protect any more.
        Guard.remove(paths, retainTool: true)

        // 2. Stop the app and the engine, then the privileged helper.
        let patterns = ["^/Applications/Mugshot\\.app/Contents/MacOS/Mugshot([[:space:]]|$)",
                        "^/Applications/Mugshot\\.app/Contents/Resources/faceid/faceid daemon([[:space:]]|$)"]
        for pattern in patterns { PackageScripts.run("/usr/bin/pkill", ["-TERM", "-f", pattern]) }
        // pkill only sends the signal: wait (max ~3 s) so the engine cannot rewrite
        // templates, logs or preferences after they are deleted below.
        for _ in 0..<30 {
            guard patterns.contains(where: { PackageScripts.run("/usr/bin/pgrep", ["-f", $0]) == 0 }) else { break }
            usleep(100_000)
        }
        guard patterns.allSatisfy({ PackageScripts.run("/usr/bin/pgrep", ["-f", $0]) == 1 }) else {
            return report.fail("could not confirm app and engine exit; app and user state kept")
        }
        PackageScripts.run("/bin/launchctl", ["bootout", "system/\(helperLabel)"])
        guard PackageScripts.run("/bin/launchctl", ["print", "system/\(helperLabel)"]) != 0 else {
            return report.fail("helper still loaded; retry removal")
        }
        report.note("helper stopped")

        // 3. The console user's state, done as that user (never root inside a home).
        //    Only the app can delete its Keychain item, so the app stays when this fails.
        var userCleaned = false
        if let user = PackageScripts.consoleUser() {
            userCleaned = cleanUser(uid: user.uid, deleteData: options.deleteData, report: report)
        } else {
            report.fail("no console user: per-user data, permissions and Keychain item left in place")
        }

        guard userCleaned else { return report.fail("user cleanup incomplete; app kept for retry") }

        // 4. Recovery copies of Apple PAM files, once they match the restored file.
        //    A differing copy (e.g. sudo before the include was added) is kept and reported.
        for name in ["screensaver", "sudo"] {
            let file = (paths.pamDir as NSString).appendingPathComponent(name)
            let backup = file + ".bak-faceid"
            guard FileManager.default.fileExists(atPath: backup) else { continue }
            if FileManager.default.contentsEqual(atPath: file, andPath: backup) {
                try? FileManager.default.removeItem(atPath: backup)
            } else {
                report.note("kept \(backup) (differs from the current file; original Apple copy)")
            }
        }

        // 4b. Machine state (enrollment seal included), the seal right and receipts.
        finishMachineCleanup(paths, report: report) {
            if !options.keepApp { removeApp(report: report) }
        }
    }

    // Both the helper and CLI keep the state directory as a retry signal until
    // receipts and the seal right have been dealt with.
    static func finishMachineCleanup(_ paths: InstallerPaths, report: InstallReport,
                                     removeBundle: () -> Void = {}) {
        SystemInstaller.removeSealRight()
        guard SystemInstaller.rightDefinition(SystemInstaller.sealRight) == nil else {
            return report.fail("could not remove enrollment seal right")
        }
        // Recursive bundle removal can fail halfway. Keep receipts and the
        // independent recovery CLI until that operation has succeeded.
        removeBundle()
        guard report.ok else { return }
        for receipt in receipts {
            let status = PackageScripts.run("/usr/sbin/pkgutil", ["--pkg-info", receipt])
            if status == 1 { continue }
            guard status == 0, PackageScripts.run("/usr/sbin/pkgutil", ["--forget", receipt]) == 0 else {
                return report.fail("could not clear package receipt \(receipt)")
            }
        }
        if geteuid() == 0 { unlink("/Library/Logs/Mugshot-guard.log") }
        do { try FileManager.default.removeItem(atPath: paths.stateDir) }
        catch CocoaError.fileNoSuchFile { }
        catch { return report.fail("could not remove machine state: \(error.localizedDescription)") }
        report.note("machine state and package receipts cleared")
    }

    /// false when the app's own cleanup (Keychain item, login item) could not run.
    @discardableResult
    private static func cleanUser(uid: uid_t, deleteData: Bool, report: InstallReport) -> Bool {
        let app = appPath + "/Contents/MacOS/Mugshot"
        var appCleaned = true
        // Only the app may delete its Data Protection Keychain item and login item.
        // Run the app only when it is this signed Mugshot build: a planted bundle at
        // the same path must not execute as the user on root's behalf.
        if FileManager.default.isExecutableFile(atPath: app), isOwnApp() {
            var arguments = ["--uninstall-user"]
            if deleteData { arguments.append("--delete-data") }
            if PackageScripts.runAsUser(uid, app, arguments) == 0 {
                report.note("Keychain password and login item cleared")
            } else {
                report.fail("the app could not finish user cleanup")
                return false
            }
        } else {
            guard appAbsent(at: appPath, report: report) else { return false }
            report.warn("app already missing; the user’s Keychain and login registrations could not be checked")
        }
        for service in ["Accessibility", "Camera", "ListenEvent", "PostEvent"] {
            if PackageScripts.runAsUser(uid, "/usr/bin/tccutil", ["reset", service, bundleID]) != 0 {
                report.warn("could not reset " + service + " permission")
            }
        }
        for label in legacyAgents {
            PackageScripts.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
            if let home = home(uid) {
                PackageScripts.runAsUser(uid, "/bin/rm", ["-f", "\(home)/Library/LaunchAgents/\(label).plist"])
            }
        }
        guard deleteData else { return appCleaned }
        guard let home = home(uid) else {
            report.fail("could not locate the console user’s home; data cleanup incomplete")
            return false
        }
        PackageScripts.runAsUser(uid, "/usr/bin/defaults", ["delete", bundleID])
        for relative in userDataPaths {
            if PackageScripts.runAsUser(uid, "/bin/rm", ["-rf", "\(home)/\(relative)"]) != 0 {
                appCleaned = false
                report.fail("could not remove \(relative)")
            }
        }
        if appCleaned { report.note("console user face data, preferences and caches deleted") }
        return appCleaned
    }

    private static func home(_ uid: uid_t) -> String? {
        guard let pw = getpwuid(uid), let dir = pw.pointee.pw_dir else { return nil }
        let path = String(cString: dir)
        return path.hasPrefix("/") && path != "/" ? path : nil
    }

    private static func isOwnApp() -> Bool {
        var info = stat()
        guard lstat(appPath, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        return Bundle(path: appPath)?.bundleIdentifier == bundleID
            && SystemInstaller.bundleMatchesOwnSigner(URL(fileURLWithPath: appPath))
    }

    // Only ENOENT means removal has already finished. A damaged or unreadable
    // bundle still needs its signed cleanup tool, receipts and recovery state.
    static func appAbsent(at path: String, report: InstallReport) -> Bool {
        var info = stat()
        if lstat(path, &info) != 0 && errno == ENOENT { return true }
        report.fail("Mugshot is incomplete or could not be verified. Restore the signed app and retry removal.")
        return false
    }

    private static func removeApp(report: InstallReport) {
        let fm = FileManager.default
        guard isOwnApp() else {
            if appAbsent(at: appPath, report: report) { report.note("app already removed") }
            return
        }
        do {
            try fm.removeItem(atPath: appPath)
            report.note("app removed")
        } catch {
            report.fail("could not remove \(appPath): \(error.localizedDescription)")
        }
    }
}
