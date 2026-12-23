// Exercise the real cleanup sequence without invoking launchctl, pkgutil,
// Authorization Services or an installed app. Only a private fixture is writable.
import Foundation

struct InstallerPaths { let stateDir: String; let pamDir: String }
final class InstallReport {
    var ok = true
    func fail(_ message: String) { ok = false }
    func note(_ message: String) {}
    func warn(_ message: String) {}
}
enum SystemInstaller {
    static let isRoot = true
    static let sealRight = "test"
    static var rightRemains = false
    static func rightDefinition(_ name: String) -> Int? { rightRemains ? 1 : nil }
    static func removeSealRight() {}
    static func uninstallAuthorization(_ paths: InstallerPaths, report: InstallReport, retainTool: Bool) { precondition(retainTool) }
    static func uninstallSudo(_ paths: InstallerPaths, report: InstallReport, retainTool: Bool) { precondition(retainTool) }
    static func wrappedRights(_ paths: InstallerPaths) -> [String] { [] }
    static func pamStillReferencesModule(_ paths: InstallerPaths) -> Bool { false }
    static func bundleMatchesOwnSigner(_ url: URL) -> Bool { false }
}
enum TokenPairing { static func disableAll(_ paths: InstallerPaths, report: InstallReport) {} }
enum Guard { static func remove(_ paths: InstallerPaths, retainTool: Bool) { precondition(retainTool) } }
enum PackageScripts {
    static var failure = ""
    static var commands: [String] = []
    static func consoleUser() -> (uid: uid_t, name: String)? { nil }
    @discardableResult static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let command = arguments[0]
        commands.append(command)
        if tool == "/usr/bin/pgrep" { return failure == "pgrep" ? 2 : 1 }
        if command == "print" { return failure == "helper" ? 0 : 1 }
        if command == "--pkg-info" && failure == "absent" { return 1 }
        return command == failure ? 2 : 0
    }
    @discardableResult static func runAsUser(_ uid: uid_t, _ tool: String, _ args: [String]) -> Int32 {
        fatalError("no console user in this fixture")
    }
}

@main struct UninstallRecoveryTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let paths = InstallerPaths(stateDir: state.path, pamDir: root.path)
        try fm.createDirectory(at: state, withIntermediateDirectories: false)
        let damaged = root.appendingPathComponent("Mugshot.app")
        try fm.createDirectory(at: damaged, withIntermediateDirectories: false)
        let invalid = InstallReport()
        precondition(!FullUninstaller.appAbsent(at: damaged.path, report: invalid))
        precondition(!invalid.ok && fm.fileExists(atPath: state.path))
        let absent = InstallReport()
        precondition(FullUninstaller.appAbsent(at: root.appendingPathComponent("missing").path, report: absent))
        precondition(absent.ok)
        for issue in ["pgrep", "helper", "no console"] {
            PackageScripts.failure = issue
            PackageScripts.commands = []
            let report = InstallReport()
            FullUninstaller.run(paths, options: .init(keepApp: true), report: report)
            precondition(!report.ok && fm.fileExists(atPath: state.path))
            precondition(!PackageScripts.commands.contains("--forget"))
            if issue == "pgrep" { precondition(!PackageScripts.commands.contains("bootout")) }
        }
        let tool = state.appendingPathComponent("mugshot-guard")
        try Data("fixture".utf8).write(to: tool)
        let partial = InstallReport()
        FullUninstaller.finishMachineCleanup(paths, report: partial) {
            partial.fail("partial bundle deletion")
        }
        precondition(!partial.ok && fm.fileExists(atPath: tool.path))
        precondition(!PackageScripts.commands.contains("--forget"))
        for issue in ["right", "--pkg-info", "--forget", "", "absent"] {
            SystemInstaller.rightRemains = issue == "right"
            PackageScripts.failure = issue
            PackageScripts.commands = []
            let report = InstallReport()
            FullUninstaller.finishMachineCleanup(paths, report: report)
            let complete = issue.isEmpty || issue == "absent"
            precondition(report.ok == complete && fm.fileExists(atPath: state.path) != complete)
            if issue == "absent" { precondition(!PackageScripts.commands.contains("--forget")) }
        }
        print("PASS uninstall interruption, failed cleanup, retry and absent receipts")
    }
}
