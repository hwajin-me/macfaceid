// touchid-helper — déclenche Touch ID via LocalAuthentication.
//
//   touchid-helper --check     -> "AVAILABLE" (exit 0) ou "UNAVAILABLE:..." (exit 1)
//   touchid-helper "raison"    -> "OK" (exit 0) / "FAIL" (exit 1) / erreur (exit 2)
//
// Compilation :
//   swiftc -O -o touchid-helper touchid-helper.swift -framework LocalAuthentication
import Foundation
import LocalAuthentication

let touchIDLanguage: String = {
    let raw = (ProcessInfo.processInfo.environment["FACEID_LANG"] ?? Locale.preferredLanguages.first ?? "en")
        .replacingOccurrences(of: "_", with: "-").lowercased()
    if raw.hasPrefix("pt-br") { return "pt-BR" }
    if raw.hasPrefix("zh-hans") || raw == "zh" || raw.hasPrefix("zh-cn") || raw.hasPrefix("zh-sg") { return "zh-Hans" }
    let base = String(raw.split(separator: "-").first ?? "en")
    return ["en", "fr", "es", "de", "it", "nl", "ja", "ko", "ru"].contains(base) ? base : "en"
}()

let touchIDReasons: [String: String] = ["en": "authenticate sudo", "fr": (touchIDReasons[touchIDLanguage] ?? touchIDReasons["en"]!), "es": "autenticar sudo", "de": "sudo authentifizieren", "it": "autenticare sudo", "pt-BR": "autenticar sudo", "nl": "sudo authenticeren", "ja": "sudoを認証", "zh-Hans": "认证 sudo", "ko": "sudo 인증", "ru": "аутентифицировать sudo"]

let ctx = LAContext()
// On gère le mot de passe via notre propre modal : masque le fallback natif.
ctx.localizedFallbackTitle = ""

var err: NSError?
let policy: LAPolicy = .deviceOwnerAuthenticationWithBiometrics

if CommandLine.arguments.contains("--check") {
    let ok = ctx.canEvaluatePolicy(policy, error: &err)
    print(ok ? "AVAILABLE" : "UNAVAILABLE:\(err?.localizedDescription ?? "?")")
    exit(ok ? 0 : 1)
}

guard ctx.canEvaluatePolicy(policy, error: &err) else {
    FileHandle.standardError.write(
        "no-biometrics:\(err?.localizedDescription ?? "?")\n".data(using: .utf8)!)
    exit(2)
}

let reason = CommandLine.arguments.count > 1 && !CommandLine.arguments[1].hasPrefix("--")
    ? CommandLine.arguments[1]
    : (touchIDReasons[touchIDLanguage] ?? touchIDReasons["en"]!)

let sem = DispatchSemaphore(value: 0)
var success = false
ctx.evaluatePolicy(policy, localizedReason: reason) { ok, _ in
    success = ok
    sem.signal()
}
sem.wait()

print(success ? "OK" : "FAIL")
exit(success ? 0 : 1)
