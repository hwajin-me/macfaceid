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

        // 1. System authentication.
        SystemInstaller.uninstallAuthorization(paths, report: report)
        SystemInstaller.uninstallSudo(paths, report: report)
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
        Guard.remove(paths)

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
        PackageScripts.run("/bin/launchctl", ["bootout", "system/\(helperLabel)"])
        report.note("helper stopped")

        // 3. The console user's state, done as that user (never root inside a home).
        //    Only the app can delete its Keychain item, so the app stays when this fails.
        var userCleaned = false
        if let user = PackageScripts.consoleUser() {
            userCleaned = cleanUser(uid: user.uid, deleteData: options.deleteData, report: report)
        } else {
            report.warn("no console user: per-user data, permissions and Keychain item left in place")
        }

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
        try? FileManager.default.removeItem(atPath: paths.stateDir)
        SystemInstaller.removeSealRight()
        for receipt in receipts where PackageScripts.run("/usr/sbin/pkgutil", ["--pkg-info", receipt]) == 0 {
            PackageScripts.run("/usr/sbin/pkgutil", ["--forget", receipt])
        }
        report.note("package receipts forgotten")

        // 5. The app bundle, only when it really is Mugshot signed by our certificate.
        if !options.keepApp {
            if userCleaned {
                removeApp(report: report)
            } else {
                report.warn("app kept so its Keychain item can still be removed: log in and run this again")
            }
        }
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
                appCleaned = false
                report.warn("the app could not clear its Keychain item; remove 'us.myong.mugshot.lock-screen' manually if present")
            }
        } else {
            report.note("app missing or not this signed build: its Keychain item, if any, cannot be cleared from here")
        }
        for service in ["Accessibility", "Camera", "ListenEvent", "PostEvent"] {
            PackageScripts.runAsUser(uid, "/usr/bin/tccutil", ["reset", service, bundleID])
        }
        report.note("privacy permissions reset")
        for label in legacyAgents {
            PackageScripts.run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
            if let home = home(uid) {
                PackageScripts.runAsUser(uid, "/bin/rm", ["-f", "\(home)/Library/LaunchAgents/\(label).plist"])
            }
        }
        guard deleteData, let home = home(uid) else { return appCleaned }
        PackageScripts.runAsUser(uid, "/usr/bin/defaults", ["delete", bundleID])
        for relative in userDataPaths {
            PackageScripts.runAsUser(uid, "/bin/rm", ["-rf", "\(home)/\(relative)"])
        }
        report.note("face data, preferences and caches deleted")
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

    private static func removeApp(report: InstallReport) {
        let fm = FileManager.default
        var info = stat()
        guard lstat(appPath, &info) == 0 else { return report.note("app already removed") }
        guard (info.st_mode & S_IFMT) == S_IFDIR, isOwnApp() else {
            return report.warn("\(appPath) is not this Mugshot build; left in place")
        }
        do {
            try fm.removeItem(atPath: appPath)
            report.note("app removed")
        } catch {
            report.fail("could not remove \(appPath): \(error.localizedDescription)")
        }
    }
}
