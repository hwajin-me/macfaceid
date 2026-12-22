// `mugshotctl token on|off`: Face ID as a smart card in Apple's own prompts (ctktoken/).
//
// Off by default. On registers the token in the console user's session and adds one value to that
// account's AuthenticationAuthority; off removes exactly that value and the token. The password
// stays in the account throughout, and works in the token's PIN field as well. If the app is
// deleted, its token disappears with it and macOS asks for the password as before.
import Foundation
import OpenDirectory

enum TokenPairing {
    private static let host = FullUninstaller.appPath + "/Contents/Library/MugshotTokenHost.app"
    private static func recordFile(_ paths: InstallerPaths) -> String { paths.stateDir + "/token.plist" }

    static func enable(_ paths: InstallerPaths, report: InstallReport) {
        guard let user = PackageScripts.consoleUser() else { return report.fail("no console user") }
        guard FileManager.default.fileExists(atPath: host + "/Contents/embedded.provisionprofile"),
              SystemInstaller.bundleMatchesOwnSigner(URL(fileURLWithPath: host)) else {
            return report.fail("this build has no token extension (it needs a provisioning profile)")
        }
        disableAll(paths, report: report)
        guard report.ok else { return }
        guard let hash = output(uid: user.uid, host + "/Contents/MacOS/MugshotTokenHost", ["add"]),
              let value = TokenIdentity.value(hash) else { return report.fail("the token could not be registered") }
        // Written down first: whatever happens next, off knows what to remove.
        guard save([user.name: [value]], paths) else {
            removeToken(user.uid)
            return report.fail("could not record the pairing")
        }
        do { try record(user.name).addValue(value, toAttribute: kODAttributeTypeAuthenticationAuthority) } catch {
            disableAll(paths, report: report)
            return report.fail("could not pair the token: \(error.localizedDescription)")
        }
        PackageScripts.runAsUser(user.uid, "/usr/sbin/sc_auth", ["identities"])   // macOS notices the pairing
        report.note("Face ID token on for \(user.name): leave the PIN empty for Face ID, or type the login password")
    }

    static func disableAll(_ paths: InstallerPaths, report: InstallReport) {
        guard let users = NSDictionary(contentsOfFile: recordFile(paths)) as? [String: [String]] else { return }
        var left = users
        for (name, recorded) in users {
            do {
                let account = try record(name)
                let current = try account.values(forAttribute: kODAttributeTypeAuthenticationAuthority) as? [String] ?? []
                for value in TokenIdentity.ours(recorded: recorded, record: current) {
                    try account.removeValue(value, fromAttribute: kODAttributeTypeAuthenticationAuthority)
                }
                left[name] = nil
                report.note("Face ID token unpaired from \(name)")
            } catch { report.fail("could not unpair the token from \(name): \(error.localizedDescription)") }
            if let uid = getpwnam(name)?.pointee.pw_uid { removeToken(uid) }
        }
        if left.isEmpty { try? FileManager.default.removeItem(atPath: recordFile(paths)) } else { _ = save(left, paths) }
    }

    private static func removeToken(_ uid: uid_t) {
        guard SystemInstaller.bundleMatchesOwnSigner(URL(fileURLWithPath: host)) else { return }
        PackageScripts.runAsUser(uid, host + "/Contents/MacOS/MugshotTokenHost", ["remove"])
    }

    private static func record(_ name: String) throws -> ODRecord {
        try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
            .record(withRecordType: kODRecordTypeUsers, name: name, attributes: nil)
    }

    private static func save(_ users: [String: [String]], _ paths: InstallerPaths) -> Bool {
        var info = stat()
        try? FileManager.default.createDirectory(atPath: paths.stateDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o755])
        guard lstat(paths.stateDir, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == 0,
              info.st_mode & 0o022 == 0,
              let data = try? PropertyListSerialization.data(fromPropertyList: users, format: .xml, options: 0) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: recordFile(paths)), options: .atomic)) != nil
    }

    /// The one line a tool prints, run in the user's session (at most 30 s).
    private static func output(uid: uid_t, _ tool: String, _ arguments: [String]) -> String? {
        let process = Process(), pipe = Pipe(), done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["asuser", String(uid), "/usr/bin/sudo", "-H", "-u", "#\(uid)", tool] + arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardOutput = pipe
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard done.wait(timeout: .now() + 30) == .success else { process.terminate(); return nil }
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
    }
}
