// Uninstaller.swift — retirer Mugshot proprement, depuis l'app.
//
// Jusqu'ici la seule marche à suivre était celle du README : désactiver sudo, quitter,
// mettre l'app à la corbeille. Qui jette l'app sans passer par les réglages laisse
// derrière lui le module PAM dans /usr/local/lib, la règle dans /etc/pam.d/sudo_local,
// l'enregistrement du daemon privilégié — et surtout la ligne `pam_tid.so` commentée
// dans /etc/pam.d/sudo, donc **Touch ID système désactivé pour sudo, définitivement**.
// Rien dans l'interface ne pouvait le réparer.
import AppKit
import ServiceManagement
import Security

enum Uninstaller {

    struct Outcome {
        var steps: [String] = []
        var failure: String?
    }

    /// Séquence complète. `deleteData` efface aussi le visage enrôlé.
    /// La réponse arrive sur le thread principal.
    @MainActor static func run(deleteData: Bool, done: @escaping (Outcome) -> Void) {
        // 1. Défaire la configuration système. C'est la seule étape qui exige le daemon
        //    root, et la seule dont l'oubli abîme durablement la machine.
        //
        // `outcome` vit DANS la closure et non à l'extérieur : muter une variable
        // capturée depuis une closure concurrente est refusé par le compilateur Swift
        // de macOS 14. La closure n'étant appelée qu'une fois, rien n'est perdu.
        let hadIntegration = systemIntegrationInstalled
        let finishSystemSide: (Bool, String) -> Void = { ok, msg in
            var outcome = Outcome()
            guard ok else {
                outcome.failure = msg
                done(outcome)
                return
            }
            if hadIntegration { outcome.steps.append(L("uninstall.step.pam")) }
            guard let controller = NSApp.delegate as? AppController else {
                done(Outcome(failure: L("uninstall.incomplete")))
                return
            }
            controller.prepareForRemoval { stopped in
                guard stopped else {
                    controller.removalFailed()
                    done(Outcome(failure: L("uninstall.incomplete")))
                    return
                }
                Settings.shared.screenUnlockEnabled = false
                ProfileAutoSync.shared.stop()
                guard removeUserState(deleteData: deleteData) else {
                    controller.removalFailed()
                    done(Outcome(failure: L("uninstall.incomplete")))
                    return
                }
                outcome.steps.append(L("uninstall.step.helper"))
                outcome.steps.append(L("uninstall.step.login"))
                if deleteData { outcome.steps.append(L("uninstall.step.data")) }
                if historyLeft { outcome.steps.append(L("history.sync.left")) }
                done(outcome)
            }
        }

        if hadIntegration {
            // disableSudo défait aussi le plugin d'autorisation et les droits enveloppés.
            // withHelper enregistre le daemon privilégié s'il manque — ce qui est le cas
            // après une installation par le paquet, où l'Installeur a branché sudo tout
            // seul et où SMAppService n'a jamais servi.
            HelperManager.shared.withHelper({ HelperManager.shared.uninstallSystem($0) },
                                            finishSystemSide)
        } else if FileManager.default.fileExists(atPath: stateDirectory) {
            // Déverrouillage de l'écran seul : ni sudo ni plugin, mais le sceau root, le
            // droit de scellement et les reçus du paquet restent à retirer.
            HelperManager.shared.withHelper({ HelperManager.shared.finishUninstall($0) },
                                            finishSystemSide)
        } else {
            // Rien à défaire côté système : on ne réveille pas le daemon root pour rien,
            // et on évite de demander une autorisation à quelqu'un qui s'en va.
            finishSystemSide(true, "")
        }
    }

    /// État machine (sceau d'enrôlement, sauvegarde des droits), propriété de root.
    static let stateDirectory = "/Library/Application Support/Mugshot"

    /// sudo, écran verrouillé ou invites administrateur encore branchés sur Mugshot.
    /// Le plugin et la règle screensaver comptent même quand sudo est désactivé.
    static var systemIntegrationInstalled: Bool {
        let screensaver = (try? String(contentsOfFile: "/etc/pam.d/screensaver", encoding: .utf8)) ?? ""
        let sudo = (try? String(contentsOfFile: "/etc/pam.d/sudo", encoding: .utf8)) ?? ""
        let plugin = "/Library/Security/SecurityAgentPlugins/MugshotAuth.bundle"
        let staged = (try? FileManager.default.contentsOfDirectory(atPath: "/etc/pam.d")) ?? []
        return Status.sudoActive
            || PAMConfig.lines(sudo).contains { $0.hasPrefix(PAMConfig.disabledTouchIDMarker) }
            || staged.contains(where: PAMConfig.isStagingFile)
            || ["", ".new", ".previous"].contains { FileManager.default.fileExists(atPath: plugin + $0) }
            || FileManager.default.fileExists(atPath: "/usr/local/lib/pam/pam_faceid.so.new")
            || screensaver.contains("/usr/local/lib/pam/pam_faceid.so")
            || FileManager.default.fileExists(atPath: "/usr/local/lib/pam/pam_faceid.so")
            || authorizationRightsWrapped
    }

    /// Administrator rights still routed through Mugshot, even if MugshotAuth.bundle went
    /// missing: uninstall must unwrap them, or the prompts keep pointing at a gone plugin.
    /// Read-only: AuthorizationRightGet needs no authorization.
    static var authorizationRightsWrapped: Bool {
        if FileManager.default.fileExists(atPath: stateDirectory + "/authorization-backup.plist") { return true }
        func definition(_ right: String) -> [String: Any]? {
            var raw: CFDictionary?
            guard AuthorizationRightGet(right, &raw) == errAuthorizationSuccess else { return nil }
            return raw as? [String: Any]
        }
        if definition(faceRight) != nil { return true }
        return wrappableRights.contains { right in
            guard let rule = definition(right)?["rule"] else { return false }
            return (rule as? [String])?.contains(faceRight) == true || rule as? String == faceRight
        }
    }

    // Keep in sync with installer/AuthorizationRules.swift (faceRight, defaultRights, legacyRights).
    private static let faceRight = "us.myong.mugshot.authorization.face"
    private static let wrappableRights = [
        "system.preferences", "system.preferences.datetime", "system.preferences.energysaver",
        "system.preferences.network", "system.preferences.printing", "system.preferences.sharing",
        "system.preferences.softwareupdate", "system.preferences.startupdisk", "system.preferences.timemachine",
        "system.privilege.admin", "system.install.software", "authenticate-admin-nonshared",
        "com.apple.system-extensions.admin",
        "com.apple.desktopservices", "com.apple.ServiceManagement.blesshelper",
        "com.apple.backgroundtaskmanagement.manage-daemons", "system.keychain.modify",
        "system.preferences.accessibility", "system.preferences.parental-controls",
        "system.services.networkextension.filtering", "system.services.networkextension.vpn",
        "com.apple.XType.fontmover.install", "com.apple.XType.fontmover.remove",
        "com.apple.installassistant.macos",
        "com.apple.app-sandbox.create-symlink",
        "com.apple.app-sandbox.set-attributes",
        "com.apple.app-sandbox.replace-file",
    ]

    /// Tout ce qui appartient à l'utilisateur et que seule l'app signée peut retirer :
    /// élément Keychain (Data Protection), ouverture à la session, daemon privilégié.
    /// `deleteData` efface aussi visages, vecteurs adaptatifs, préférences et caches.
    /// Copies in iCloud that could not be removed: said at the end, nothing is left here to try again.
    private static var historyLeft = false
    @discardableResult
    static func removeUserState(deleteData: Bool) -> Bool {
        let helperCleared = HelperManager.shared.unregister()
        let keychainCleared = LoginPasswordStore.delete()
        let history = HistorySync.shared.uninstall(deleteData: deleteData)
        historyLeft = history.copies
        let peerCleared = PeerSigningKey.delete()
        let syncCleared = ProfileSyncCredential.remove()
        UserDefaults.standard.removeObject(forKey: "faceid.profileAutoSync.v1")
        var complete = helperCleared && keychainCleared && history.passphrase && peerCleared && syncCleared
        if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
            do { try SMAppService.mainApp.unregister() } catch { complete = false }
        }
        if deleteData {
            let fm = FileManager.default
            func remove(_ url: URL) {
                do { try fm.removeItem(at: url) }
                catch CocoaError.fileNoSuchFile { }
                catch { complete = false }
            }
            remove(URL(fileURLWithPath: Paths.supportDir))
            let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
            for relative in ["Caches/us.myong.mugshot", "HTTPStorages/us.myong.mugshot",
                             "Saved Application State/us.myong.mugshot.savedState"] {
                remove(library.appendingPathComponent(relative))
            }
            PreferenceSync.shared.stop()
            if let domain = Bundle.main.bundleIdentifier {
                UserDefaults.standard.removePersistentDomain(forName: domain)
                if !UserDefaults.standard.synchronize() { complete = false }
            }
        }
        return complete
    }

    /// Met le bundle à la corbeille puis quitte. Appelé après `run`.
    @MainActor static func trashAppAndQuit() {
        let url = Bundle.main.bundleURL
        NSWorkspace.shared.recycle([url]) { moved, error in
            DispatchQueue.main.async {
                guard error == nil, !moved.isEmpty else {
                    (NSApp.delegate as? AppController)?.removalFailed()
                    let alert = NSAlert()
                    alert.messageText = L("uninstall.incomplete")
                    alert.informativeText = error?.localizedDescription ?? ""
                    alert.runModal()
                    return
                }
                quitOnly()
            }
        }
    }

    /// Quitter sans jeter le bundle (l'utilisateur préfère le supprimer lui-même).
    @MainActor static func quitOnly() {
        AppController.suppressQuitWarning = true
        NSApp.terminate(nil)
    }
}
