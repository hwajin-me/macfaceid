// Protocole XPC partagé entre l'app (client) et le daemon root (MugshotHelper).
// Compilé dans les deux cibles. Méthodes explicites (pas de runCommand générique)
// pour réduire la surface : le daemon ne fait QUE activer/désactiver sudo.
import Foundation

@objc(MugshotHelperProtocol)
public protocol MugshotHelperProtocol {
    func prepareSeal(withReply reply: @escaping (Bool, String) -> Void)
    func sealEnrollment(authorization: Data, threshold: Double, liveness: Bool, peerRequired: Bool, peerKey: String?, camera: String?, expectedSHA256: String, reply: @escaping (Bool, String) -> Void)
    /// Seals this Mac's requester public key alongside the approver key, and the `SealLimits`.
    func sealEnrollment(authorization: Data, threshold: Double, liveness: Bool, peerRequired: Bool, peerKey: String?, requesterKey: String?, camera: String?, limits: [String: Int], expectedSHA256: String, reply: @escaping (Bool, String) -> Void)
    func sealEnrollment(authorization: Data, threshold: Double, liveness: Bool, peerRequired: Bool, peerKey: String?, requesterKey: String?, camera: String?, backupCamera: String?, limits: [String: Int], expectedSHA256: String, reply: @escaping (Bool, String) -> Void)
    /// Adjust only Mugshot's position in an existing sudo_local file.
    func setReattachFirst(_ enabled: Bool, authorization: Data, withReply reply: @escaping (Bool, String) -> Void)
    /// Adds Apple's pam_tid.so to sudo_local when sudo has no Touch ID rule.
    func enableTouchID(authorization: Data, withReply reply: @escaping (Bool, String) -> Void)
    /// Installe le module PAM + écrit /etc/pam.d/sudo_local (exécuté en root).
    func enableSudo(authorization: Data, withReply reply: @escaping (Bool, String) -> Void)
    /// Retire l'intégration sudo (exécuté en root).
    func disableSudo(withReply reply: @escaping (Bool, String) -> Void)
    /// One system component from Settings: 1 = sudo and the screen saver (PAM module), 2 =
    /// administrator prompts (authorization plug-in), 3 = the smart-card token. Installing needs an administrator's
    /// confirmation (`authorization`); removing only restores the native prompts and needs none.
    func setComponent(_ component: Int, enabled: Bool, authorization: Data, withReply reply: @escaping (Bool, String) -> Void)
    /// Version du helper, pour vérifier l'accord app/daemon.
    func version(withReply reply: @escaping (String) -> Void)
    /// Le helper peut-il écrire dans /etc/pam.d ? Sans Accès complet au disque, non.
    ///
    /// Posé en question à part pour que l'app puisse *demander avant d'agir* : elle
    /// déduisait auparavant l'absence d'autorisation d'un « Operation not permitted »
    /// survenu au milieu de l'installation, donc après avoir laissé croire que ça
    /// marchait. Ne modifie rien.
    func checkAccess(withReply reply: @escaping (Bool, String) -> Void)
    /// Last step of an uninstall from the app: forget the package receipts and the
    /// authorization backup once no right is wrapped any more. Never removes the app.
    func finishUninstall(withReply reply: @escaping (Bool, String) -> Void)
}

/// Nom du service mach + label du daemon (partagé app/helper).
public let kMugshotHelperMachService = "us.myong.mugshot.Helper"
public let kMugshotHelperVersion = "16"
