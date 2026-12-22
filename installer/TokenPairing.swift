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
    private static let hostTool = host + "/Contents/MacOS/MugshotTokenHost"
    private static func recordFile(_ paths: InstallerPaths) -> String { paths.stateDir + "/token.plist" }

    static func enable(_ paths: InstallerPaths, report: InstallReport) {
        guard let user = PackageScripts.consoleUser() else { return report.fail("no console user") }
        // Over SSH or fast user switching, sudo's caller may be someone else.
        if let caller = ProcessInfo.processInfo.environment["SUDO_UID"], caller != String(user.uid) {
            return report.fail("only \(user.name), who is logged in at the screen, can turn this on for that account")
        }
        guard FileManager.default.fileExists(atPath: host + "/Contents/embedded.provisionprofile"),
              let before = hostIdentity(), hostIsOurs() else {
            return report.fail("this build has no token extension (it needs a provisioning profile)")
        }
        exclusively(paths, report: report) {
            disable(paths, only: user.name, report: report)
            guard report.ok, var users = load(paths, report: report) else { return }
            guard let hash = output(uid: user.uid, hostTool, ["add"]),
                  let value = TokenIdentity.value(hash) else {
                removeToken(user.uid)   // it may have got as far as registering
                return report.fail("the token could not be registered")
            }
            // Administrators can rename the app: the key must come from the host checked above.
            guard hostIdentity() == before, hostIsOurs() else {
                removeToken(user.uid)
                return report.fail("Mugshot changed while the token was being registered")
            }
            // Written down first: whatever happens next, off knows what to remove.
            users[user.name] = [value]
            guard save(users, paths) else {
                removeToken(user.uid)
                return report.fail("could not record the pairing")
            }
            do { try record(user.name).addValue(value, toAttribute: kODAttributeTypeAuthenticationAuthority) } catch {
                disable(paths, only: user.name, report: report)
                return report.fail("could not pair the token: \(error.localizedDescription)")
            }
            PackageScripts.runAsUser(user.uid, "/usr/sbin/sc_auth", ["identities"])   // macOS notices the pairing
            report.note("Face ID token on for \(user.name): leave the PIN empty for Face ID, or type the login password")
        }
    }

    /// Every account's token. A failure means an account may still name the token: callers that
    /// go on to delete the app or the state folder must stop there.
    static func disableAll(_ paths: InstallerPaths, report: InstallReport) {
        guard FileManager.default.fileExists(atPath: recordFile(paths)) else { return }
        exclusively(paths, report: report) { disable(paths, only: nil, report: report) }
    }

    private static func disable(_ paths: InstallerPaths, only: String?, report: InstallReport) {
        guard let users = load(paths, report: report) else { return }
        var left = users
        for (name, recorded) in users where only == nil || name == only {
            do {
                let account = try record(name)
                let current = try account.values(forAttribute: kODAttributeTypeAuthenticationAuthority) as? [String] ?? []
                for value in TokenIdentity.ours(recorded: recorded, record: current) {
                    try account.removeValue(value, fromAttribute: kODAttributeTypeAuthenticationAuthority)
                }
                left[name] = nil
                report.note("Face ID token unpaired from \(name)")
            } catch {
                // A deleted account has nothing left to unpair.
                if getpwnam(name) == nil { left[name] = nil; continue }
                report.fail("could not unpair the token from \(name): \(error.localizedDescription)")
            }
            if let uid = getpwnam(name)?.pointee.pw_uid { removeToken(uid) }
        }
        if left.isEmpty { try? FileManager.default.removeItem(atPath: recordFile(paths)) }
        else if left != users, !save(left, paths) { report.fail("could not update the pairing record") }
    }

    /// nil (and a failure) when the record exists but cannot be read: it must not pass for "off".
    private static func load(_ paths: InstallerPaths, report: InstallReport) -> [String: [String]]? {
        guard FileManager.default.fileExists(atPath: recordFile(paths)) else { return [:] }
        guard let users = NSDictionary(contentsOfFile: recordFile(paths)) as? [String: [String]] else {
            report.fail("\(recordFile(paths)) is damaged: remove the ;tokenidentity; value from the account with dscl, then delete it")
            return nil
        }
        return users
    }

    /// One change at a time, between the command line, the app's helper and an uninstall.
    private static func exclusively(_ paths: InstallerPaths, report: InstallReport, _ body: () -> Void) {
        guard trustedStateDir(paths) else { return report.fail("unsafe state directory") }
        let lock = open(paths.stateDir + "/token.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return report.fail("could not lock the token state") }
        defer { close(lock) }
        for attempt in 0... {
            if flock(lock, LOCK_EX | LOCK_NB) == 0 { break }
            guard attempt < 300 else { return report.fail("another token change is still running") }
            usleep(200_000)
        }
        body()
    }

    private static func removeToken(_ uid: uid_t) {
        guard hostIsOurs() else { return }
        PackageScripts.runAsUser(uid, hostTool, ["remove"])
    }

    private static func hostIsOurs() -> Bool {
        SystemInstaller.bundleMatchesOwnSigner(URL(fileURLWithPath: host), identifier: "us.myong.mugshot.tokenhost")
    }

    /// Changes when the app, the host or its program is replaced or renamed, even if put back.
    private static func hostIdentity() -> [String]? {
        var identity = [String]()
        for path in [FullUninstaller.appPath, host, hostTool] {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            identity.append("\(info.st_dev) \(info.st_ino) \(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)")
        }
        return identity
    }

    private static func record(_ name: String) throws -> ODRecord {
        try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes))
            .record(withRecordType: kODRecordTypeUsers, name: name, attributes: nil)
    }

    private static func save(_ users: [String: [String]], _ paths: InstallerPaths) -> Bool {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: users, format: .xml, options: 0) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: recordFile(paths)), options: .atomic)) != nil
    }

    private static func trustedStateDir(_ paths: InstallerPaths) -> Bool {
        var info = stat()
        try? FileManager.default.createDirectory(atPath: paths.stateDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o755])
        return lstat(paths.stateDir, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == 0
            && info.st_mode & 0o022 == 0
    }

    /// The one line a tool prints, run in the user's session (at most 30 s; the host gives up by itself before that).
    private static func output(uid: uid_t, _ tool: String, _ arguments: [String]) -> String? {
        let process = Process(), pipe = Pipe(), done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["asuser", String(uid), "/usr/bin/sudo", "-H", "-u", "#\(uid)", tool] + arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardOutput = pipe
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard done.wait(timeout: .now() + 30) == .success else { kill(process.processIdentifier, SIGKILL); return nil }
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
    }
}
