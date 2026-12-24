// MugshotHelper — daemon root (LaunchDaemon via SMAppService). Reçoit en XPC les
// ordres enable/disable sudo et exécute les scripts privilégiés en root, avec une
// vraie attribution système (pas d'authtrampoline) → l'écriture /etc/pam.d passe.
// N'accepte QUE les connexions d'un client signé comme nous (CodesignCheck).
import Foundation
import Security

/// Chemin de l'exécutable du helper, fiable même lancé par launchd.
func helperExecutablePath() -> String {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buf, &size) == 0 else { return CommandLine.arguments[0] }
    return String(cString: buf)
}

/// <App>.app/Contents/Resources déduit depuis .../Contents/MacOS/MugshotHelper.
func resourcesDir() -> URL {
    URL(fileURLWithPath: helperExecutablePath())
        .resolvingSymlinksInPath()
        .deletingLastPathComponent()   // Contents/MacOS
        .deletingLastPathComponent()   // Contents
        .appendingPathComponent("Resources")
}

final class HelperDelegate: NSObject, NSXPCListenerDelegate, MugshotHelperProtocol {
    // Auto-arrêt après inactivité : un process root ne doit pas traîner, ET ça permet
    // qu'un nouvel octroi TCC (Accès complet au disque) soit pris en compte au relancement.
    private let stateQueue = DispatchQueue(label: "us.myong.mugshot.Helper.state")
    private let idleQueue = DispatchQueue(label: "us.myong.mugshot.Helper.idle")
    private var idleWork: DispatchWorkItem?
    /// Operations in flight: the idle exit must never interrupt an install.
    private var busy = 0
    private func resetIdle() {
        idleQueue.async {
            self.idleWork?.cancel()
            let w = DispatchWorkItem { if self.busy == 0 { exit(0) } else { self.resetIdle() } }
            self.idleWork = w
            self.idleQueue.asyncAfter(deadline: .now() + 20, execute: w)
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        guard (try? CodesignCheck.codeSigningMatches(pid: c.processIdentifier)) == true else {
            NSLog("MugshotHelper: connexion refusée (signature client invalide)")
            return false
        }
        // The PID check above is racy (PID reuse). For signed builds the connection
        // itself enforces the identity on the client's audit token for every message:
        // the Mugshot app identifier, signed by the helper's own leaf certificate.
        // A root helper without a certificate cannot bind the client identity: refuse rather than
        // rely on the PID alone (installs refuse ad hoc builds anyway).
        guard let leaf = SystemInstaller.ownLeafRequirement() else {
            NSLog("MugshotHelper: connexion refusée (helper sans certificat)")
            return false
        }
        // The engine only reports scans. Which of the two it is comes from the PID, so it only
        // chooses: a client that is not what it seemed fails the requirement of its choice.
        if (try? CodesignCheck.signingIdentifier(pid: c.processIdentifier)) == "faceid" {
            c.setCodeSigningRequirement("identifier \"faceid\" and " + leaf)
            c.exportedInterface = NSXPCInterface(with: MugshotFailureProtocol.self)
            c.exportedObject = FailureStore(uid: c.effectiveUserIdentifier) { [self] working in
                idleQueue.sync { busy += working ? 1 : -1 }
                if !working { resetIdle() }
            }
        } else {
            c.setCodeSigningRequirement("identifier \"us.myong.mugshot\" and " + leaf)
            c.exportedInterface = NSXPCInterface(with: MugshotHelperProtocol.self)
            c.exportedObject = self
        }
        c.resume()
        resetIdle()
        return true
    }

    /// Same compiled installer as `mugshotctl` and the package: no shell script.
    private func perform(_ body: @escaping (InstallerPaths, InstallReport) -> Void, reply: @escaping (Bool, String) -> Void) {
        idleQueue.sync { busy += 1 }
        stateQueue.async {
            defer {
                self.idleQueue.sync { self.busy -= 1 }
                self.resetIdle()
            }
            let report = InstallReport()
            body(InstallerPaths(resources: resourcesDir()), report)
            reply(report.ok, report.text)
        }
    }

    /// sudo, screen lock and administrator prompts (authorization plugin).
    func prepareSeal(withReply reply: @escaping (Bool, String) -> Void) {
        perform({ _, report in
            if SystemInstaller.prepareSealRight() != errAuthorizationSuccess { report.fail("cannot prepare seal authorization") }
        }, reply: reply)
    }

    func sealEnrollment(authorization: Data, threshold: Double, liveness: Bool, peerRequired: Bool, peerKey: String?, camera: String?, expectedSHA256: String, reply: @escaping (Bool, String) -> Void) {
        seal(authorization: authorization, threshold: threshold, liveness: liveness, peerRequired: peerRequired, peerKey: peerKey, requesterKey: nil, camera: camera, backupCamera: nil, limits: nil, expectedSHA256: expectedSHA256, reply: reply)
    }

    func sealEnrollment(authorization: Data, threshold: Double, liveness: Bool, peerRequired: Bool, peerKey: String?, requesterKey: String?, camera: String?, limits: [String: Int], expectedSHA256: String, reply: @escaping (Bool, String) -> Void) {
        sealEnrollment(authorization: authorization, threshold: threshold, liveness: liveness,
                       peerRequired: peerRequired, peerKey: peerKey, requesterKey: requesterKey,
                       camera: camera, backupCamera: nil, limits: limits,
                       expectedSHA256: expectedSHA256, reply: reply)
    }

    func sealEnrollment(authorization: Data, threshold: Double, liveness: Bool, peerRequired: Bool, peerKey: String?, requesterKey: String?, camera: String?, backupCamera: String?, limits: [String: Int], expectedSHA256: String, reply: @escaping (Bool, String) -> Void) {
        seal(authorization: authorization, threshold: threshold, liveness: liveness, peerRequired: peerRequired, peerKey: peerKey, requesterKey: requesterKey, camera: camera, backupCamera: backupCamera, limits: limits, expectedSHA256: expectedSHA256, reply: reply)
    }

    private func seal(authorization: Data, threshold: Double, liveness: Bool, peerRequired: Bool, peerKey: String?, requesterKey: String?, camera: String?, backupCamera: String?, limits: [String: Int]?, expectedSHA256: String, reply: @escaping (Bool, String) -> Void) {
        guard let uid = NSXPCConnection.current()?.effectiveUserIdentifier else { reply(false, "missing caller"); return }
        perform({ _, report in
            guard authorization.count == MemoryLayout<AuthorizationExternalForm>.size else { return report.fail("invalid authorization") }
            var form = AuthorizationExternalForm()
            _ = withUnsafeMutableBytes(of: &form) { authorization.copyBytes(to: $0) }
            var auth: AuthorizationRef?
            guard AuthorizationCreateFromExternalForm(&form, &auth) == errAuthorizationSuccess, let auth else {
                return report.fail("invalid authorization")
            }
            defer { AuthorizationFree(auth, [.destroyRights]) }
            guard SystemInstaller.prepareSealRight() == errAuthorizationSuccess else { return report.fail("cannot prepare seal right") }
            let status = SystemInstaller.sealRight.withCString { name -> OSStatus in
                var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
                return withUnsafeMutablePointer(to: &item) { pointer in
                    var rights = AuthorizationRights(count: 1, items: pointer)
                    return AuthorizationCopyRights(auth, &rights, nil, [.extendRights], nil)
                }
            }
            guard status == errAuthorizationSuccess else { return report.fail("seal authorization denied") }
            SystemInstaller.seal(uid: uid, threshold: threshold, liveness: liveness, peerRequired: peerRequired, peerKey: peerKey, requesterKey: requesterKey, camera: camera, backupCamera: backupCamera, limits: limits, expectedSHA256: expectedSHA256, report: report)
        }, reply: reply)
    }

    /// The caller proved an administrator confirmed this change (the seal right is
    /// authenticate-admin-nonshared). Turning Face ID on for sudo and admin prompts changes every
    /// user's authentication, so it needs one; turning it off only restores the native prompts.
    private func adminConfirmed(_ authorization: Data, report: InstallReport) -> Bool {
        guard authorization.count == MemoryLayout<AuthorizationExternalForm>.size else {
            report.fail("invalid authorization"); return false
        }
        var form = AuthorizationExternalForm()
        _ = withUnsafeMutableBytes(of: &form) { authorization.copyBytes(to: $0) }
        var auth: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(&form, &auth) == errAuthorizationSuccess, let auth else {
            report.fail("invalid authorization"); return false
        }
        defer { AuthorizationFree(auth, [.destroyRights]) }
        guard SystemInstaller.prepareSealRight() == errAuthorizationSuccess else {
            report.fail("cannot prepare seal right"); return false
        }
        let status = SystemInstaller.sealRight.withCString { name -> OSStatus in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCopyRights(auth, &rights, nil, [.extendRights], nil)
            }
        }
        guard status == errAuthorizationSuccess else { report.fail("administrator confirmation denied"); return false }
        return true
    }

    func enableSudo(authorization: Data, withReply reply: @escaping (Bool, String) -> Void) {
        perform({ paths, report in
            guard self.adminConfirmed(authorization, report: report) else { return }
            SystemInstaller.installSudo(paths, report: report)
            if report.ok { SystemInstaller.installAuthorization(paths, report: report) }
        }, reply: reply)
    }
    func enableTouchID(authorization: Data, withReply reply: @escaping (Bool, String) -> Void) {
        perform({ paths, report in
            guard self.adminConfirmed(authorization, report: report) else { return }
            SystemInstaller.enableTouchID(paths, report: report)
        }, reply: reply)
    }
    func setReattachFirst(_ enabled: Bool, authorization: Data, withReply reply: @escaping (Bool, String) -> Void) {
        perform({ paths, report in
            guard self.adminConfirmed(authorization, report: report) else { return }
            SystemInstaller.setReattachFirst(enabled, paths: paths, report: report)
        }, reply: reply)
    }
    func setComponent(_ component: Int, enabled: Bool, authorization: Data, withReply reply: @escaping (Bool, String) -> Void) {
        perform({ paths, report in
            guard (1...3).contains(component) else { return report.fail("unknown component") }
            if enabled {
                guard self.adminConfirmed(authorization, report: report) else { return }
                if component == 1 { SystemInstaller.installSudo(paths, report: report) }
                else if component == 2 { SystemInstaller.installAuthorization(paths, report: report) }
                else { TokenPairing.enable(paths, report: report) }
            } else if component == 3 {
                TokenPairing.disableAll(paths, report: report)
            } else if component == 1 {
                SystemInstaller.uninstallSudo(paths, report: report)
            } else {
                SystemInstaller.uninstallAuthorization(paths, report: report)
            }
        }, reply: reply)
    }
    func disableSudo(withReply reply: @escaping (Bool, String) -> Void) {
        perform({ paths, report in
            SystemInstaller.uninstallAuthorization(paths, report: report, retainTool: true)
            SystemInstaller.uninstallSudo(paths, report: report, retainTool: true)
        }, reply: reply)
    }
    func finishUninstall(withReply reply: @escaping (Bool, String) -> Void) {
        perform({ paths, report in
            guard SystemInstaller.wrappedRights(paths).isEmpty, !SystemInstaller.pamStillReferencesModule(paths) else {
                return report.fail("administrator rights are still wrapped")
            }
            TokenPairing.disableAll(paths, report: report)
            guard report.ok else { return }   // its record lives in the state directory too
            Guard.remove(paths, retainTool: true)  // its binary lives in the state directory
            FullUninstaller.finishMachineCleanup(paths, report: report)
        }, reply: reply)
    }
    func version(withReply reply: @escaping (String) -> Void) {
        reply(kMugshotHelperVersion)
    }

    /// Crée puis efface aussitôt un fichier témoin dans /etc/pam.d. C'est la seule
    /// façon fiable de savoir si l'Accès complet au disque est accordé : TCC ne
    /// répond qu'au moment de l'écriture. Le témoin est un fichier caché qu'aucune
    /// règle PAM n'inclut, donc inerte même s'il survivait à un arrêt brutal.
    func checkAccess(withReply reply: @escaping (Bool, String) -> Void) {
        let probe = "/etc/pam.d/.mugshot-access-probe"
        stateQueue.async {
            var fd = open(probe, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd < 0 && errno == EEXIST {
                guard unlink(probe) == 0 else {
                    reply(false, "cannot write to /etc/pam.d: \(String(cString: strerror(errno)))")
                    return
                }
                fd = open(probe, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            }
            if fd >= 0 {
                close(fd)
                if unlink(probe) == 0 {
                    reply(true, "write access to /etc/pam.d granted")
                    return
                }
            }
            reply(false, "cannot write to /etc/pam.d: \(String(cString: strerror(errno)))")
        }
    }
}

let delegate = HelperDelegate()
let listener = NSXPCListener(machServiceName: kMugshotHelperMachService)
listener.delegate = delegate
listener.resume()
RunLoop.main.run()
