// mugshotctl — signed command-line manager for Mugshot's system integration.
//
//   sudo mugshotctl install   [--sudo] [--authorization]
//   sudo mugshotctl uninstall [--sudo] [--authorization]
//   sudo mugshotctl uninstall --all [--delete-data] [--keep-app]
//        mugshotctl status    [--json]
//   sudo mugshotctl token on|off   (Face ID as a smart card in Apple's own prompts; see TokenPairing)
//   sudo mugshotctl guard     (safety net, run by the us.myong.mugshot.guard LaunchDaemon)
//   sudo mugshotctl seal [--user NAME] [--threshold X] [--peer-key B64] [--requester-key B64] [--camera ID]
//        (--peer-key "" forgets the paired Mac; a required peer without a key is refused)
//
// Without a part flag, install/uninstall act on both. Copies of this binary also serve
// as the package's preinstall/postinstall (see PackageScripts).
import Foundation

let arguments = CommandLine.arguments
if let context = PackageScripts.context(arguments: arguments) {
    exit(PackageScripts.main(context))
}

func usage() -> Never {
    fputs("""
    usage: sudo mugshotctl install   [--sudo] [--authorization]
           sudo mugshotctl uninstall [--sudo] [--authorization]
           sudo mugshotctl uninstall --all [--delete-data] [--keep-app]
                mugshotctl status    [--json]
           sudo mugshotctl token on|off
           sudo mugshotctl guard
           sudo mugshotctl seal [--user NAME] [--threshold X] [--peer-key B64] [--requester-key B64] [--camera ID]
           (--peer-key "" forgets the paired Mac; --camera "" forgets the camera)
    Test-only (refused as root): --pam-dir DIR --module-dir DIR

    """, stderr)
    exit(64)
}

guard arguments.count >= 2 else { usage() }
let command = arguments[1]
if command == "token" {
    guard arguments.count == 3, ["on", "off"].contains(arguments[2]) else { usage() }
    guard SystemInstaller.isRoot else {
        fputs("mugshotctl: token changes how this account authenticates; run it with sudo.\n", stderr)
        exit(77)
    }
    let report = InstallReport(), paths = InstallerPaths.forRunningBinary()
    if arguments[2] == "on" { TokenPairing.enable(paths, report: report) } else { TokenPairing.disableAll(paths, report: report) }
    print(report.text)
    exit(report.ok ? 0 : 1)
}
var options = Set<String>()
var paths = InstallerPaths.forRunningBinary()
var sealUser: String?
var sealThreshold: Double?
var sealRequesterKey: String?
var sealPeerKey: String?
var sealCamera: String?
var index = 2
while index < arguments.count {
    let option = arguments[index]
    switch option {
    case "--user", "--threshold", "--peer-key", "--requester-key", "--camera":
        guard command == "seal", index + 1 < arguments.count else { usage() }
        index += 1
        if option == "--user" { sealUser = arguments[index] }
        else if option == "--requester-key" { sealRequesterKey = arguments[index] }
        else if option == "--peer-key" { sealPeerKey = arguments[index] }
        else if option == "--camera" { sealCamera = arguments[index] }
        else {
            guard let value = Double(arguments[index]), value.isFinite else { usage() }
            sealThreshold = value
        }
    case "--sudo", "--authorization", "--json", "--all", "--delete-data", "--keep-app":
        options.insert(option)
    case "--pam-dir", "--module-dir", "--resources":
        // Redirected paths exist for unprivileged tests only, never for real installs.
        guard !SystemInstaller.isRoot, index + 1 < arguments.count else { usage() }
        index += 1
        switch option {
        case "--pam-dir": paths.pamDir = arguments[index]
        case "--module-dir": paths.moduleDir = arguments[index]
        default: paths.resources = URL(fileURLWithPath: arguments[index])
        }
    default:
        usage()
    }
    index += 1
}
let redirected = paths.pamDir != "/etc/pam.d"
// --delete-data / --keep-app only make sense with uninstall --all; never ignore them silently.
if (options.contains("--delete-data") || options.contains("--keep-app"))
    && !(command == "uninstall" && options.contains("--all")) { usage() }
let both = !options.contains("--sudo") && !options.contains("--authorization")
let doSudo = both || options.contains("--sudo")
let doAuthorization = both || options.contains("--authorization")

switch command {
case "install", "uninstall":
    guard SystemInstaller.isRoot || redirected else {
        fputs("mugshotctl: \(command) changes system authentication; run it with sudo.\n", stderr)
        exit(77)
    }
    let report = InstallReport()
    if command == "uninstall" && options.contains("--all") {
        guard !redirected else { usage() }
        FullUninstaller.run(paths, options: .init(deleteData: options.contains("--delete-data"),
                                                  keepApp: options.contains("--keep-app")), report: report)
        print(report.text)
        exit(report.ok ? 0 : 1)
    }
    if command == "install" {
        let hadIntegration = (SystemInstaller.status(paths)["sudo"] as? Bool == true) || !SystemInstaller.wrappedRights(paths).isEmpty
        if doSudo { SystemInstaller.installSudo(paths, report: report) }
        if report.ok && !redirected && (doSudo || doAuthorization || hadIntegration), let user = PackageScripts.consoleUser() {
            let sealReport = InstallReport()
            SystemInstaller.seal(uid: user.uid, threshold: PackageScripts.threshold(user.uid), liveness: PackageScripts.liveness(user.uid), peerRequired: PackageScripts.peerRequired(user.uid), carryOver: true, report: sealReport)
            if !sealReport.ok { report.warn(sealReport.text) }
        }
        if doAuthorization && report.ok && !redirected { SystemInstaller.installAuthorization(paths, report: report) }
    } else {
        // Authorization first: it is the part that can block administrator prompts.
        if doAuthorization && !redirected { SystemInstaller.uninstallAuthorization(paths, report: report) }
        if doSudo { SystemInstaller.uninstallSudo(paths, report: report) }
    }
    print(report.text)
    exit(report.ok ? 0 : 1)
case "seal":
    guard options.isEmpty, !redirected else { usage() }
    guard SystemInstaller.isRoot else { exit(77) }
    let uid: uid_t?
    if let name = sealUser { uid = getpwnam(name)?.pointee.pw_uid }
    else { uid = PackageScripts.consoleUser()?.uid }
    guard let uid else { fputs("no enrollment user\n", stderr); exit(1) }
    // From preferences the user's own programs can write: say what is about to be sealed.
    print("head turn on every scan: \(PackageScripts.liveness(uid) ? "yes" : "no"), paired Mac required: \(PackageScripts.peerRequired(uid) ? "yes" : "no"), threshold: \(sealThreshold ?? PackageScripts.threshold(uid))")
    let report = InstallReport()
    SystemInstaller.seal(uid: uid, threshold: sealThreshold ?? PackageScripts.threshold(uid), liveness: PackageScripts.liveness(uid), peerRequired: PackageScripts.peerRequired(uid), peerKey: sealPeerKey, requesterKey: sealRequesterKey, camera: sealCamera, report: report)
    print(report.text)
    exit(report.ok ? 0 : 1)
case "guard":
    // Run by the us.myong.mugshot.guard LaunchDaemon; safe to run by hand.
    exit(Guard.run(paths))
case "status":
    let status = SystemInstaller.status(paths)
    if options.contains("--json") {
        let data = try JSONSerialization.data(withJSONObject: status, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    } else {
        for key in status.keys.sorted() { print("\(key): \(status[key]!)") }
    }
    // Non-zero when wrapped rights depend on a plugin that cannot load.
    if status["authorizationHealthy"] as? Bool == false {
        fputs("authorization rights are wrapped but the plugin is missing or invalid: run sudo mugshotctl install --authorization or uninstall --authorization\n", stderr)
        exit(1)
    }
default:
    usage()
}
