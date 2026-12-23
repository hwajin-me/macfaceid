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
        var warnings: [String] = []
        var failure: String?
    }

    /// Séquence complète. `deleteData` efface aussi le visage enrôlé.
    /// La réponse arrive sur le thread principal.
    static func run(deleteData: Bool, done: @escaping (Outcome) -> Void) {
        // 1. Défaire la configuration système. C'est la seule étape qui exige le daemon
        //    root, et la seule dont l'oubli abîme durablement la machine.
        //
        // `outcome` vit DANS la closure et non à l'extérieur : muter une variable
        // capturée depuis une closure concurrente est refusé par le compilateur Swift
        // de macOS 14. La closure n'étant appelée qu'une fois, rien n'est perdu.
        let hadIntegration = systemIntegrationInstalled
        let finishSystemSide: (Bool, String) -> Void = { ok, msg in
            var outcome = Outcome()
            if ok {
                // Only claim PAM/authorization were undone when something was there.
                if hadIntegration { outcome.steps.append(L("uninstall.step.pam")) }
            } else if !systemIntegrationInstalled {
                // Integration is gone but a final step (receipts, state) failed: say so.
                outcome.warnings.append(msg)
            } else {
                // La règle est encore là : on s'arrête plutôt que de jeter l'app en
                // laissant sudo pointer vers un module qu'on vient de supprimer.
                outcome.failure = msg
                // Liste de capture explicite : sans elle, la closure référence la
                // variable et non sa valeur, ce que le compilateur de macOS 14 refuse.
                DispatchQueue.main.async { [outcome] in done(outcome) }
                return
            }

            // 2. Désenregistrer le daemon privilégié et l'ouverture à la session, puis
            //    effacer le mot de passe du Keychain et, si demandé, les données.
            Settings.shared.screenUnlockEnabled = false
            if !removeUserState(deleteData: deleteData) {
                outcome.warnings.append(L("uninstall.warn.keychain"))
            }
            outcome.steps.append(L("uninstall.step.helper"))
            outcome.steps.append(L("uninstall.step.login"))
            if deleteData { outcome.steps.append(L("uninstall.step.data")) }

            DispatchQueue.main.async { [outcome] in done(outcome) }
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
        return Status.sudoActive
            || FileManager.default.fileExists(atPath: "/Library/Security/SecurityAgentPlugins/MugshotAuth.bundle")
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
    ]

    /// Tout ce qui appartient à l'utilisateur et que seule l'app signée peut retirer :
    /// élément Keychain (Data Protection), ouverture à la session, daemon privilégié.
    /// `deleteData` efface aussi visages, vecteurs adaptatifs, préférences et caches.
    @discardableResult
    static func removeUserState(deleteData: Bool) -> Bool {
        HelperManager.shared.unregister()
        let keychainCleared = LoginPasswordStore.delete()
        PeerSigningKey.delete()
        let syncCleared = ProfileSyncCredential.remove()
        UserDefaults.standard.removeObject(forKey: "faceid.profileAutoSync.v1")
        if #available(macOS 13.0, *) { try? SMAppService.mainApp.unregister() }
        if deleteData {
            let fm = FileManager.default
            try? fm.removeItem(atPath: Paths.supportDir)
            let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
            for relative in ["Caches/us.myong.mugshot", "HTTPStorages/us.myong.mugshot",
                             "Saved Application State/us.myong.mugshot.savedState"] {
                try? fm.removeItem(at: library.appendingPathComponent(relative))
            }
            if let domain = Bundle.main.bundleIdentifier {
                UserDefaults.standard.removePersistentDomain(forName: domain)
                UserDefaults.standard.synchronize()
            }
        }
        return keychainCleared && syncCleared
    }

    /// Met le bundle à la corbeille puis quitte. Appelé après `run`.
    @MainActor static func trashAppAndQuit() {
        AppController.suppressQuitWarning = true
        let url = Bundle.main.bundleURL
        NSWorkspace.shared.recycle([url]) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    /// Quitter sans jeter le bundle (l'utilisateur préfère le supprimer lui-même).
    @MainActor static func quitOnly() {
        AppController.suppressQuitWarning = true
        NSApp.terminate(nil)
    }
}
