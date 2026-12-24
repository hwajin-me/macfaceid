// swiftc installer/PAMConfig.swift installer/AuthorizationRules.swift tests/installer_rules.swift
import Foundation

func check(_ condition: Bool, _ message: String) {
    if !condition { fputs("FAIL: \(message)\n", stderr); exit(1) }
    print("ok  \(message)")
}

@main
struct InstallerRuleTests {
    static func main() {
        let admin: [String: Any] = ["class": "user", "group": "admin", "authenticate-user": true,
                                    "shared": false, "allow-root": true, "session-owner": false,
                                    "created": 1.0, "modified": 2.0, "version": 0]

        #if INSTALLER_TRANSACTION_TESTS
        // Non-root fixture code is deliberately unsigned; never touch real PAM or authorization rights.
        if geteuid() != 0 {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: root) }
            do {
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                let sealed = root.appendingPathComponent("sealed")
                try Data("seal".utf8).write(to: sealed)
                let fd = open(sealed.path, O_RDWR)
                check(fchmod(fd, 0) == 0 && open(sealed.path, O_RDONLY) == -1, "a closed file cannot be read")
                check(SystemInstaller.allowReading(fd, by: [getuid(), 4_000_000]), "reading allowed by account")
                close(fd)
                check((try? Data(contentsOf: sealed)) == Data("seal".utf8), "an allowed account reads it")
                check(open(sealed.path, O_WRONLY) == -1, "and cannot write it")
                var mode = stat()
                check(lstat(sealed.path, &mode) == 0 && mode.st_mode & 0o777 == 0, "its mode stays closed")
                let pam = root.appendingPathComponent("pam")
                let modules = root.appendingPathComponent("modules")
                let resources = root.appendingPathComponent("resources")
                try fm.createDirectory(at: pam, withIntermediateDirectories: true)
                try fm.createDirectory(at: modules, withIntermediateDirectories: true)
                try fm.createDirectory(at: resources.appendingPathComponent("pam"), withIntermediateDirectories: true)
                try Data("new module".utf8).write(to: resources.appendingPathComponent("pam/pam_faceid.so"))
                let module = modules.appendingPathComponent("pam_faceid.so")
                let installed = root.appendingPathComponent("installed.bundle")
                let shipped = resources.appendingPathComponent("authorization/MugshotAuth.bundle")
                func current() -> Bool? {
                    ComponentFiles.current(resources: resources, module: module.path, plugin: installed.path)
                }
                check(current() == nil, "missing components require installation checks")
                try Data("new module".utf8).write(to: module)
                for bundle in [installed, shipped] {
                    let folder = bundle.appendingPathComponent("Contents/MacOS")
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    try Data("plugin".utf8).write(to: folder.appendingPathComponent("MugshotAuth"))
                }
                check(current() == true, "matching components")
                try Data("change".utf8).write(to: installed.appendingPathComponent("Contents/MacOS/MugshotAuth"))
                check(current() == false, "same size component drift")
                try fm.removeItem(at: module)
                let sudo = "auth include sudo_local\nauth required pam_opendirectory.so\n"
                try sudo.write(to: pam.appendingPathComponent("sudo"), atomically: true, encoding: .utf8)
                // Force the late write failure with a read-only profile.
                let screen = pam.appendingPathComponent("screensaver")
                try "auth required pam_opendirectory.so\naccount required pam_opendirectory.so\n".write(to: screen, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: screen.path)
                var paths = InstallerPaths(resources: resources)
                paths.pamDir = pam.path; paths.moduleDir = modules.path
                paths.stateDir = root.appendingPathComponent("state").path
                let plugins = root.appendingPathComponent("plugins")
                paths.pluginDir = plugins.path
                try fm.createDirectory(at: plugins, withIntermediateDirectories: true)
                for suffix in ["", ".previous", ".new"] {
                    try fm.createDirectory(atPath: paths.pluginBundle.path + suffix, withIntermediateDirectories: false)
                }
                try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: plugins.path)
                let blockedRemoval = InstallReport()
                SystemInstaller.removePluginFiles(paths, report: blockedRemoval)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: plugins.path)
                check(!blockedRemoval.ok, "plug-in removal failure is reported")
                for _ in 0..<2 {
                    let cleanup = InstallReport()
                    SystemInstaller.removePluginFiles(paths, report: cleanup)
                    check(cleanup.ok && !fm.fileExists(atPath: paths.pluginBundle.path), "plug-in cleanup retry")
                }
                let earlierFailure = InstallReport()
                earlierFailure.fail("unrelated authorization failure")
                try Data("old module".utf8).write(to: module)
                SystemInstaller.uninstallSudo(paths, report: earlierFailure)
                check(!earlierFailure.ok && !fm.fileExists(atPath: module.path),
                      "independent cleanup succeeds without hiding prior failure")
                let invalidFile = pam.appendingPathComponent("sudo_local")
                let latin = Data([35, 32, 0xe9, 10]) + Data("auth optional pam_reattach.so\n".utf8)
                try latin.write(to: invalidFile)
                let invalidReport = InstallReport()
                SystemInstaller.installSudo(paths, report: invalidReport)
                let unchanged = try Data(contentsOf: invalidFile)
                check(!invalidReport.ok && unchanged == latin && !fm.fileExists(atPath: module.path),
                      "undecodable sudo_local preserved before staging")
                try fm.removeItem(at: invalidFile)
                do {
                    let sudoFile = pam.appendingPathComponent("sudo"), local = pam.appendingPathComponent("sudo_local")
                    let kept = try? Data(contentsOf: sudoFile)
                    func enable() -> Bool {
                        let result = InstallReport()
                        SystemInstaller.enableTouchID(paths, report: result)
                        return result.ok
                    }
                    let tail = "auth required pam_opendirectory.so\n"
                    try Data(tail.utf8).write(to: sudoFile)
                    check(!enable() && !fm.fileExists(atPath: local.path), "sudo that does not read sudo_local is left alone")
                    try Data((PAMConfig.includeLine + "\n" + tail).utf8).write(to: sudoFile)
                    check(enable(), "Touch ID without a sudo_local file")
                    let written = try String(contentsOf: local, encoding: .utf8)
                    let mode = try fm.attributesOfItem(atPath: local.path)[.posixPermissions] as? Int
                    check(written == PAMConfig.touchIDLine + "\n" && mode == 0o644, "one readable rule")
                    let secondOK = enable(), again = try String(contentsOf: local, encoding: .utf8)
                    check(secondOK && again == written, "a second time changes nothing")
                    try latin.write(to: local)
                    let refused = !enable(), after = try Data(contentsOf: local)
                    check(refused && after == latin, "undecodable file preserved")
                    try fm.removeItem(at: local)
                    try Data((PAMConfig.touchIDLine + "\n" + tail).utf8).write(to: sudoFile)
                    check(enable() && !fm.fileExists(atPath: local.path), "already in sudo itself")
                    if let kept { try kept.write(to: sudoFile) } else { try fm.removeItem(at: sudoFile) }
                }
                for existing in [false, true] {
                    if existing { try Data("old module".utf8).write(to: module) }
                    let report = InstallReport()
                    SystemInstaller.installSudo(paths, report: report)
                    check(!report.ok, "late screensaver failure reported")
                    check(!fm.fileExists(atPath: pam.appendingPathComponent("sudo_local").path), "new sudo_local rolled back")
                    check(!fm.fileExists(atPath: pam.appendingPathComponent("screensaver.bak-faceid").path), "new screensaver backup rolled back")
                    if existing { check((try Data(contentsOf: module)) == Data("old module".utf8), "prior module restored") }
                    else { check(!fm.fileExists(atPath: module.path), "new module removed") }
                    check((try String(contentsOf: pam.appendingPathComponent("sudo"), encoding: .utf8)) == sudo, "sudo remains original")
                }
                let profile = pam.appendingPathComponent("sudo_local")
                let rule = "auth optional /opt/homebrew/lib/pam/pam_reattach.so ignore_ssh\n"
                let original = PAMConfig.installSudoLocal(rule)
                try original.write(to: profile, atomically: true, encoding: .utf8)
                for enabled in [true, false] {
                    let result = InstallReport()
                    SystemInstaller.setReattachFirst(enabled, paths: paths, report: result)
                    let saved = try String(contentsOf: profile, encoding: .utf8)
                    check(result.ok && PAMConfig.sudoOrder(saved).applied == enabled, "authorized order write and readback")
                    if !enabled { check(saved == original, "restore original order") }
                }
                for invalid in [rule, original + PAMConfig.sudoLine + "\n", original + "auth sufficient /other/pam_faceid.so\n"] {
                    try invalid.write(to: profile, atomically: true, encoding: .utf8)
                    let result = InstallReport()
                    SystemInstaller.setReattachFirst(true, paths: paths, report: result)
                    let saved = try String(contentsOf: profile, encoding: .utf8)
                    check(!result.ok && saved == invalid, "refuse missing or ambiguous managed rule")
                }
            } catch { check(false, "transaction fixture: \(error)") }
        }
        #endif

        // ---- eligibility ----
        check(AuthorizationRules.eligibility(right: "system.preferences", definition: admin) == .wrap,
              "plain administrator rule is wrapped")
        for right in ["system.login.screensaver", "system.login.console", "authenticate",
                      "authenticate-admin", "system.preferences.accounts", "system.preferences.security",
                      "config.modify.system.preferences", "use-login-window-ui", "system.csfde.requestpassword"] {
            check(AuthorizationRules.eligibility(right: right, definition: admin) == .skip("protected right"),
                  "\(right) is never wrapped")
        }
        for name in AuthorizationRules.defaultRights where !AuthorizationRules.sharedAdminRuleRights.contains(name) {
            check(AuthorizationRules.eligibility(right: name, definition: admin) == .wrap,
                  "\(name) is not on the protected list")
        }
        check(!AuthorizationRules.defaultRights.contains(AuthorizationRules.sharedAdminRight),
              "shared rule is never a blanket caller of Face ID")
        check(AuthorizationRules.legacyRights.contains(AuthorizationRules.sharedAdminRight),
              "legacy shared-rule wrappers are still cleaned up")
        check(AuthorizationRules.defaultRights.contains("com.apple.system-extensions.admin"),
              "system extension approval is offered to Face ID")
        let extensionRule: [String: Any] = ["class": "rule", "rule": ["authenticate-admin-nonshared"]]
        check(AuthorizationRules.eligibility(right: "com.apple.system-extensions.admin",
                                             definition: extensionRule) != .wrap,
              "sole shared-admin delegate needs the shared rule present")
        check(AuthorizationRules.eligibility(right: "com.apple.system-extensions.admin",
                                             definition: extensionRule, sharedDefinition: admin) == .wrap,
              "sole shared-admin delegate is wrapped when shared rule is eligible")
        for name in ["create-symlink", "set-attributes", "replace-file"].map({ "com.apple.app-sandbox." + $0 }) {
            check(AuthorizationRules.defaultRights.contains(name)
                  && AuthorizationRules.eligibility(right: name, definition: extensionRule, sharedDefinition: admin) == .wrap
                  && AuthorizationRules.eligibility(right: name, definition: extensionRule) != .wrap,
                  "\(name) is wrapped only over a plain shared rule")
        }
        check(AuthorizationRules.eligibility(right: "authenticate-admin-nonshared", definition: admin) == .wrap,
              "plain shared administrator rule is eligible")
        check(AuthorizationRules.eligibility(right: "com.apple.system-extensions.admin",
                                             definition: AuthorizationRules.wrapperDefinition(for: "com.apple.system-extensions.admin"),
                                             sharedDefinition: admin) == .alreadyWrapped,
              "a reinstall keeps the delegator's wrapper and its backup")
        var nonshared = admin; nonshared["shared"] = false
        check(AuthorizationRules.sharedRuleCovers("com.apple.system-extensions.admin", sharedDefinition: nonshared),
              "a delegator is not wrapped again when the shared rule is")
        check(AuthorizationRules.sharedRuleCovers("com.apple.system-extensions.admin",
                                                  sharedDefinition: AuthorizationRules.wrapperDefinition(for: "authenticate-admin-nonshared")),
              "a delegator is not wrapped again when the shared rule already is")
        var sharedTrue = admin; sharedTrue["shared"] = true
        check(AuthorizationRules.eligibility(right: "authenticate-admin-nonshared", definition: sharedTrue) != .wrap,
              "shared credential rule stays native")
        check(!AuthorizationRules.sharedRuleCovers("com.apple.system-extensions.admin", sharedDefinition: sharedTrue),
              "a delegator keeps its own wrapper when the shared rule stays native")
        var sharedPassword = admin; sharedPassword["password-only"] = true
        check(AuthorizationRules.eligibility(right: "authenticate-admin-nonshared", definition: sharedPassword) != .wrap,
              "password-only shared rule stays native")
        check(AuthorizationRules.eligibility(right: "com.apple.system-extensions.admin",
                                             definition: extensionRule, sharedDefinition: sharedPassword) != .wrap,
              "dependent delegate stays native if shared rule needs password only")
        var sharedExtract = admin; sharedExtract["extract-password"] = true
        check(AuthorizationRules.eligibility(right: "authenticate-admin-nonshared", definition: sharedExtract) != .wrap,
              "password-extracting shared rule stays native")
        check(AuthorizationRules.eligibility(right: "com.apple.system-extensions.admin",
                                             definition: extensionRule, sharedDefinition: sharedExtract) != .wrap,
              "dependent delegate stays native if shared rule extracts password")
        check(AuthorizationRules.eligibility(right: "com.apple.system-extensions.admin",
                                             definition: ["class": "rule", "rule": ["authenticate-admin-nonshared"], "k-of-n": 2]) != .wrap,
              "custom rule threshold stays native")
        check(AuthorizationRules.eligibility(right: "com.apple.system-extensions.admin",
                                             definition: ["class": "rule", "rule": ["authenticate-admin-nonshared", "is-root"]]) != .wrap,
              "multi-delegate rule stays native")
        var extract = admin; extract["extract-password"] = true
        check(AuthorizationRules.eligibility(right: "system.preferences", definition: extract) != .wrap,
              "rules that extract the password stay native")
        var owner = admin; owner["session-owner"] = true
        check(AuthorizationRules.eligibility(right: "system.preferences", definition: owner) != .wrap,
              "session-owner rules stay native")
        var staff = admin; staff["group"] = "staff"
        check(AuthorizationRules.eligibility(right: "system.preferences", definition: staff) != .wrap,
              "non-admin groups stay native")
        let mechanisms: [String: Any] = ["class": "evaluate-mechanisms", "mechanisms": ["builtin:authenticate"]]
        check(AuthorizationRules.eligibility(right: "system.preferences", definition: mechanisms) != .wrap,
              "mechanism rules stay native")
        check(AuthorizationRules.eligibility(right: "system.preferences", definition: nil) == .skip("not defined on this Mac"),
              "missing right is skipped")

        // ---- wrapper ----
        let wrapper = AuthorizationRules.wrapperDefinition(for: "system.preferences")
        check(wrapper["class"] as? String == "rule" && wrapper["k-of-n"] as? Int == 1,
              "wrapper needs any one delegate")
        check(wrapper["rule"] as? [String] == [AuthorizationRules.faceRight,
                                                 "us.myong.mugshot.authorization.original.system.preferences"],
              "Face ID is tried first, then the original rule")
        check(AuthorizationRules.isWrapper(wrapper, for: "system.preferences"), "wrapper is recognised")
        check(!AuthorizationRules.isWrapper(wrapper, for: "system.privilege.admin"), "wrapper is right-specific")
        check(AuthorizationRules.eligibility(right: "system.preferences", definition: wrapper) == .alreadyWrapped,
              "install is idempotent")
        let stored = AuthorizationRules.storedOriginal(admin)
        check(stored["created"] == nil && stored["modified"] == nil && stored["version"] == nil
              && stored["group"] as? String == "admin", "stored original drops bookkeeping keys only")
        let face = AuthorizationRules.faceDefinition
        check(face["mechanisms"] as? [String] == ["MugshotAuth:admin,privileged"] && face["shared"] as? Bool == false,
              "face rule runs the privileged plugin mechanism and is not shared")

        // ---- PAM text ----
        for name in ["pam_reattach.so", "/opt/homebrew/lib/pam/pam_reattach.so", "/usr/local/lib/pam/pam_reattach.so"] {
            let lead = "# local\n\nauth\toptional  \(name) ignore_ssh\n"
            let tail = "auth sufficient pam_tid.so\n"
            let original = lead + tail
            // Touch ID: after Mugshot's rule, once, with everything else kept.
            let mine = PAMConfig.installSudoLocal(nil), both = PAMConfig.addTouchID(mine)
            check(both == PAMConfig.sudoLine + "\n" + PAMConfig.touchIDLine + "\n", "Touch ID follows Mugshot")
            check(PAMConfig.addTouchID(both) == nil, "never twice")
            let long = "auth sufficient /usr/local/lib/pam/pam_faceid.so \\\n    debug\n"
            check(PAMConfig.addTouchID(long) == long + PAMConfig.touchIDLine + "\n", "never inside a rule on several lines")
            check(PAMConfig.addTouchID("auth optional other.so \\")?.hasSuffix("\\\n\n" + PAMConfig.touchIDLine + "\n") == true,
                  "an unfinished last rule does not swallow it")
            check(PAMConfig.addTouchID(nil) == PAMConfig.touchIDLine + "\n", "without Mugshot's rule or a file")
            check(PAMConfig.installSudoLocal(both) == both, "an update keeps it")
            check(PAMConfig.uninstallSudoLocal(both!) == PAMConfig.touchIDLine + "\n", "removing Mugshot keeps it")
            check(PAMConfig.hasTouchID("auth sufficient /usr/lib/pam/pam_tid.so.2 # x\n"), "path and version")
            check(!PAMConfig.hasTouchID("#auth sufficient pam_tid.so\n# pam_tid.so\n"), "a comment is no rule")
            check(PAMConfig.addTouchID("# a\n#auth sufficient pam_tid.so\n" + mine + "auth optional other.so\n")
                == "# a\n#auth sufficient pam_tid.so\n" + mine + PAMConfig.touchIDLine + "\nauth optional other.so\n", "other lines stay")
            let normal = PAMConfig.installSudoLocal(original)
            check(normal == PAMConfig.sudoLine + "\n" + original, "default Mugshot first")
            let preferred = PAMConfig.installSudoLocal(normal, preferReattach: true)
            let manual = lead + PAMConfig.sudoLine + "\n" + tail
            check(PAMConfig.sudoOrder(manual).preferred && PAMConfig.installSudoLocal(manual) == preferred,
                  "retain existing manually selected order")
            let order = PAMConfig.sudoOrder(preferred)
            check(order.preferred && order.applied && preferred.hasPrefix(lead) && preferred.hasSuffix(tail), "optional reattach first, preserve options")
            check(PAMConfig.installSudoLocal(preferred) == preferred, "upgrade retains choice")
            check(PAMConfig.installSudoLocal(preferred, preferReattach: false) == normal, "reset order")
            check(PAMConfig.uninstallSudoLocal(preferred) == original, "remove preference and only Mugshot")
        }
        for other in ["", "# auth optional pam_reattach.so\n", "auth required pam_reattach.so\n",
                      "auth optional fake_pam_reattach.so\n", "auth sufficient pam_tid.so\nauth optional pam_reattach.so\n",
                      "auth optional pam_reattach.so \\\n ignore_ssh\n"] {
            let saved = PAMConfig.installSudoLocal(other, preferReattach: true)
            check(PAMConfig.sudoOrder(saved).preferred && !PAMConfig.sudoOrder(saved).applied &&
                  saved.hasSuffix(PAMConfig.sudoLine + "\n" + other), "ineligible rules remain after Mugshot")
        }
        let local = PAMConfig.installSudoLocal("# mine\nauth sufficient /old/pam_faceid.so\n\n")
        check(local == PAMConfig.sudoLine + "\n# mine\n", "sudo_local: our rule first, old rule replaced")
        check(PAMConfig.installSudoLocal(nil) == PAMConfig.sudoLine + "\n", "sudo_local created when missing")
        check(PAMConfig.uninstallSudoLocal(local) == "# mine\n", "sudo_local uninstall keeps other lines")
        check(PAMConfig.addSudoLocalInclude("auth include sudo_local\nauth required pam_opendirectory.so\n") == nil,
              "include is not duplicated")
        check(PAMConfig.addSudoLocalInclude("account required pam_permit.so\n") == nil,
              "include needs a recognisable layout")
        let ss = "auth required pam_opendirectory.so\naccount required pam_opendirectory.so\n"
        let installed = PAMConfig.installScreensaverRule(ss)
        check(installed == PAMConfig.lockLine + "\n" + ss, "screensaver rule before OpenDirectory")
        check(PAMConfig.installScreensaverRule(installed!) == installed, "screensaver install idempotent")
        check(PAMConfig.uninstallScreensaverRule(installed!) == ss, "screensaver uninstall restores")
        check(PAMConfig.restoreTouchID("#faceid# auth sufficient pam_tid.so\nauth required pam_opendirectory.so\n",
                                       onlyTouchID: true)
              == "auth sufficient pam_tid.so\nauth required pam_opendirectory.so\n", "Touch ID marker restored")
        check(PAMConfig.restoreTouchID("#faceid# auth required pam_other.so\nauth required pam_opendirectory.so\n",
                                       onlyTouchID: true) == nil, "only pam_tid is restored on install")
        // CRLF files: the include is recognised, not duplicated.
        check(PAMConfig.hasSudoLocalInclude("auth       include        sudo_local\r\n"), "CRLF include recognised")
        // Only real pam_faceid rules are dropped; unrelated lines mentioning it stay.
        let mixed = "auth required pam_other.so # pam_faceid migration\nauth sufficient /opt/old/pam_faceid.so\n"
        let cleaned = PAMConfig.uninstallSudoLocal(mixed)
        check(cleaned == "auth required pam_other.so # pam_faceid migration\n", "unrelated comment kept, legacy path removed")
        check(PAMConfig.containsFaceIDRule("auth optional pam_faceid.so lock\n"), "any control/path counts as a reference")
        check(!PAMConfig.containsFaceIDRule("#auth sufficient pam_faceid.so\n"), "commented rule is not a reference")
        // A wrapper whose k-of-n was altered is never treated as installed nor backed up.
        var altered = AuthorizationRules.wrapperDefinition(for: "system.preferences")
        altered["k-of-n"] = 2
        check(!AuthorizationRules.isExactWrapper(altered, for: "system.preferences"), "k-of-n 2 is not exact")
        if case .skip = AuthorizationRules.eligibility(right: "system.preferences", definition: altered) {} else {
            check(false, "altered wrapper is skipped")
        }
        check(AuthorizationRules.isExactWrapper(AuthorizationRules.wrapperDefinition(for: "system.preferences"),
                                                for: "system.preferences"), "own wrapper is exact")
        print("installer rules: all passed")
    }
}
