// Installer.app runs `preinstall` / `postinstall` from each component's scripts
// directory. In Mugshot.pkg those are copies of the signed mugshotctl binary, and a
// `component` file next to them says which part is being installed (app or system).
// Ported from the former preinstall-app, postinstall-app and postinstall-sudo scripts.
import CryptoKit
import Foundation
import Security

enum PackageScripts {
    static let app = "/Applications/Mugshot.app"

    struct Context {
        let phase: String          // preinstall | postinstall
        let component: String      // app | system
        let scriptsDir: URL
        let targetVolume: String   // $3
    }

    static func context(arguments: [String]) -> Context? {
        let invoked = URL(fileURLWithPath: arguments[0])
        guard ["preinstall", "postinstall"].contains(invoked.lastPathComponent) else { return nil }
        let folder = invoked.resolvingSymlinksInPath().deletingLastPathComponent()
        let component = (try? String(contentsOf: folder.appendingPathComponent("component"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Context(phase: invoked.lastPathComponent, component: component, scriptsDir: folder,
                       targetVolume: arguments.count > 3 ? arguments[3] : "/")
    }

    // MARK: helpers

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        // Root tools must never wait forever on a hung child (e.g. the app's --uninstall-user).
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return -1 }
        if done.wait(timeout: .now() + 60) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Runs a system tool inside the console user's GUI session, as that user.
    @discardableResult
    static func runAsUser(_ uid: uid_t, _ tool: String, _ arguments: [String]) -> Int32 {
        // -H: HOME is the user's, so tools and the app resolve ~ in the right home.
        run("/bin/launchctl", ["asuser", String(uid), "/usr/bin/sudo", "-H", "-u", "#\(uid)", tool] + arguments)
    }

    private static func preference(_ uid: uid_t, key: String) -> String? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["asuser", String(uid), "/usr/bin/sudo", "-H", "-u", "#\(uid)",
                       "/usr/bin/defaults", "read", "us.myong.mugshot", key]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        // Bounded like run(): postinstall must reach Guard.endInstall even if this stalls.
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        let output = DispatchQueue(label: "mugshot.preference")
        var data = Data()
        let drained = DispatchSemaphore(value: 0)
        do { try p.run() } catch { return nil }
        output.async {
            data = pipe.fileHandleForReading.readData(ofLength: 4096)  // a preference value is short
            drained.signal()
        }
        if done.wait(timeout: .now() + 15) == .timedOut {
            kill(p.processIdentifier, SIGKILL)
            p.waitUntilExit()
            return nil
        }
        guard drained.wait(timeout: .now() + 2) == .success, p.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func threshold(_ uid: uid_t) -> Double {
        if let raw = preference(uid, key: "faceid.threshold"), let value = Double(raw), value.isFinite { return value }
        return 0.36
    }

    static func liveness(_ uid: uid_t) -> Bool {
        // The app's default; an existing seal is only ever tightened by the package.
        guard let raw = preference(uid, key: "faceid.parallax") else { return false }
        return !["0", "false", "no"].contains(raw.lowercased())
    }

    static func peerRequired(_ uid: uid_t) -> Bool {
        guard let raw = preference(uid, key: "peer.required") else { return false }
        return ["1", "true", "yes"].contains(raw.lowercased())
    }

    static func consoleUser() -> (uid: uid_t, name: String)? {
        var info = stat()
        guard stat("/dev/console", &info) == 0, let pw = getpwuid(info.st_uid),
              let name = String(validatingUTF8: pw.pointee.pw_name) else { return nil }
        guard !["root", "loginwindow", "_mbsetupuser", ""].contains(name) else { return nil }
        return (info.st_uid, name)
    }

    static func staticCode(_ path: String) -> SecStaticCode? {
        var code: SecStaticCode?
        return SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess ? code : nil
    }

    static func verifyDeepStrict(_ path: String, requirement: String? = nil) -> Bool {
        guard let code = staticCode(path) else { return false }
        var req: SecRequirement?
        if let requirement {
            guard SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess else { return false }
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess
    }

    static func designatedRequirement(_ path: String) -> String? {
        guard let code = staticCode(path) else { return nil }
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess else { return nil }
        return text as String?
    }

    static func isAdHoc(_ path: String) -> Bool {
        guard let code = staticCode(path) else { return true }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 else { return true }
        return flags & SecCodeSignatureFlags.adhoc.rawValue != 0
    }

    static func sha256(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: phases

    static func main(_ context: Context) -> Int32 {
        guard context.targetVolume == "/" else {
            fputs("Mugshot requires the running startup volume\n", stderr)
            return 1
        }
        switch (context.phase, context.component) {
        case ("preinstall", "app"): return preinstallApp(context)
        case ("postinstall", "app"): return postinstallApp(context)
        case ("postinstall", "system"): return postinstallSystem(context)
        case ("preinstall", "system"): return 0
        default:
            fputs("Mugshot: unknown package component '\(context.component)'\n", stderr)
            return 1
        }
    }

    /// Remembers the previous signing requirement and stops the running app/engine.
    static func preinstallApp(_ context: Context) -> Int32 {
        Guard.beginInstall(InstallerPaths(resources: context.scriptsDir))
        let previous = context.scriptsDir.appendingPathComponent("previous-app-requirement")
        if FileManager.default.fileExists(atPath: app), let requirement = designatedRequirement(app) {
            try? requirement.write(to: previous, atomically: true, encoding: .utf8)
        }
        for pattern in ["^/Applications/Mugshot\\.app/Contents/MacOS/Mugshot([[:space:]]|$)",
                        "^/Applications/Mugshot\\.app/Contents/Resources/faceid/faceid daemon([[:space:]]|$)"] {
            // pkill: 0 = stopped, 1 = nothing matched; anything else is an error.
            guard [0, 1].contains(run("/usr/bin/pkill", ["-TERM", "-f", pattern])) else {
                Guard.endInstall(InstallerPaths(resources: context.scriptsDir))
                return 1
            }
        }
        return 0
    }

    static func postinstallApp(_ context: Context) -> Int32 {
        defer { Guard.endInstall(InstallerPaths(resources: context.scriptsDir)) }
        guard FileManager.default.fileExists(atPath: app) else {
            fputs("Mugshot: installed app is missing\n", stderr)
            return 1
        }
        guard let expected = try? String(contentsOf: context.scriptsDir.appendingPathComponent("expected-app-sha256"),
                                          encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else {
            fputs("Mugshot: missing payload verification metadata\n", stderr)
            return 1
        }
        guard sha256(app + "/Contents/MacOS/Mugshot") == expected else {
            fputs("Mugshot: Installer kept a different app version; refusing to open stale setup\n", stderr)
            return 1
        }
        guard verifyDeepStrict(app) else {
            fputs("Mugshot: installed app failed signature verification\n", stderr)
            return 1
        }
        guard let user = consoleUser() else {
            print("Mugshot: no logged-in user; setup will open on first manual launch")
            return 0
        }

        // A changed signing identity invalidates Accessibility and Camera grants.
        var resetGrant = false
        let previous = context.scriptsDir.appendingPathComponent("previous-app-requirement")
        if let old = try? String(contentsOf: previous, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !old.isEmpty {
            resetGrant = !verifyDeepStrict(app, requirement: old)
        } else {
            resetGrant = isAdHoc(app)
        }
        if resetGrant {
            if runAsUser(user.uid, "/usr/bin/pkill", ["-TERM", "-x", "System Settings"]) > 1 {
                fputs("Mugshot: quit System Settings before approving the new application\n", stderr)
            }
            for service in ["Accessibility", "Camera"] where
                runAsUser(user.uid, "/usr/bin/tccutil", ["reset", service, "us.myong.mugshot"]) != 0 {
                fputs("Mugshot: could not clear the old \(service) identity; quit System Settings and approve the current app\n", stderr)
            }
        }
        if runAsUser(user.uid, "/usr/bin/open", ["-a", app, "--args", "--setup"]) != 0 {
            fputs("Mugshot: could not open setup; open Mugshot from Applications to continue\n", stderr)
        }
        return 0
    }

    /// sudo, screen lock and administrator prompts, from resources inside this component.
    static func postinstallSystem(_ context: Context) -> Int32 {
        let paths = InstallerPaths(resources: context.scriptsDir)
        let report = InstallReport()
        SystemInstaller.installSudo(paths, report: report)
        if report.ok, let user = consoleUser() {
            let sealReport = InstallReport()
            SystemInstaller.seal(uid: user.uid, threshold: threshold(user.uid), liveness: liveness(user.uid), peerRequired: peerRequired(user.uid), carryOver: true, report: sealReport)
            if !sealReport.ok { report.warn(sealReport.text) }
        }
        if report.ok { SystemInstaller.installAuthorization(paths, report: report) }
        print(report.text)
        Guard.endInstall(paths)
        return report.ok ? 0 : 1
    }
}
