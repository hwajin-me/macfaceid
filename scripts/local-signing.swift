import Foundation
import Security
import Darwin
let fm = FileManager.default, env = ProcessInfo.processInfo.environment
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let home = URL(fileURLWithPath: env["MUGSHOT_SIGNING_HOME"] ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Mugshot/Signing").path)
let name = "Mugshot Local Development"
func fail(_ s: String) throws -> Never { throw NSError(domain: s, code: 1) }
struct Result { let code: Int32; let out: String; let err: String }
@discardableResult func run(_ args: [String], check: Bool = true, secret: String = "") throws -> Result {
    let p = Process(), out = Pipe(), err = Pipe(); p.executableURL = URL(fileURLWithPath: args[0]); p.arguments = Array(args.dropFirst()); p.standardOutput = out; p.standardError = err
    let group = DispatchGroup(), lock = NSLock(); var a = Data(), b = Data(); try p.run()
    group.enter(); DispatchQueue.global().async { let d = out.fileHandleForReading.readDataToEndOfFile(); lock.lock(); a = d; lock.unlock(); group.leave() }
    group.enter(); DispatchQueue.global().async { let d = err.fileHandleForReading.readDataToEndOfFile(); lock.lock(); b = d; lock.unlock(); group.leave() }
    p.waitUntilExit(); group.wait(); let r = Result(code: p.terminationStatus, out: String(decoding: a, as: UTF8.self), err: String(decoding: b, as: UTF8.self))
    if check && r.code != 0 { var s = r.err.trimmingCharacters(in: .whitespacesAndNewlines); if !secret.isEmpty { s = s.replacingOccurrences(of: secret, with: "<REDACTED>") }; try fail("\((args[0] as NSString).lastPathComponent) failed: \(s.suffix(1600))") }; return r
}
func temporary<T>(_ prefix: String, _ body: (URL) throws -> T) throws -> T { let u = fm.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString); try fm.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); defer { try? fm.removeItem(at: u) }; return try body(u) }
func text(_ p: URL) throws -> String { try String(contentsOf: p, encoding: .utf8) }
func write(_ s: String, _ p: URL, mode: Int = 0o600) throws { try s.write(to: p, atomically: false, encoding: .utf8); try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: p.path) }
func matches(_ pattern: String, _ s: String) -> [[String]] { let r = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]); let ns = s as NSString; return r.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in (0..<m.numberOfRanges).map { ns.substring(with: m.range(at: $0)) } } }
func requirement(_ app: String) throws -> String { let r = try run(["/usr/bin/codesign", "-d", "-r-", "--verbose=4", app], check: false); guard r.code == 0, let m = matches("^(?:# )?designated => (.+)$", r.out + r.err).first else { try fail("Cannot read signing identity: \(app)") }; return m[1] }
func hasAdminTrust(_ fp: String) throws -> Bool { try temporary("mugshot-trust-") { dir in
    let path = dir.appendingPathComponent("trust.plist"); let r = try run(["/usr/bin/security", "trust-settings-export", "-d", path.path], check: false)
    if r.code != 0 || !fm.fileExists(atPath: path.path) { return false }
    let p = try PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil) as? [String: Any]
    let entries = p?["trustList"] as? [String: [String: Any]]; let settings = entries?[fp.uppercased()]?["trustSettings"] as? [[String: Any]] ?? []
    return settings.contains { $0["kSecTrustSettingsPolicyName"] as? String == "CodeSigning" && [1, 2].contains($0["kSecTrustSettingsResult"] as? Int ?? 1) }
} }
func ensureTrusted(_ data: [String: String], _ keychain: URL) throws {
    let fp = data["fingerprint"] ?? ""; guard fp.range(of: "^[A-Fa-f0-9]{40}$", options: .regularExpression) != nil else { try fail("Invalid signing certificate fingerprint") }
    let listing = try run(["/usr/bin/security", "list-keychains", "-d", "user"]).out
    let search = matches("\"([^\"]*)\"", listing).map { $0[1] }
    if !search.contains(keychain.path) { try run(["/usr/bin/security", "list-keychains", "-d", "user", "-s"] + search + [keychain.path]) }
    var valid = try run(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning", keychain.path]).out
    let domain = env["MUGSHOT_SIGN_TRUST_DOMAIN"] ?? "admin"
    let trusted = domain == "admin" ? try hasAdminTrust(fp) : true
    if !valid.contains(fp) || !trusted {
        var trust: [String]
        if domain == "admin" { trust = ["/usr/bin/security", "add-trusted-cert", "-d"]; if env["CI"] == "true" { trust = ["/usr/bin/sudo", "-n"] + trust } }
        else if domain == "user" { trust = ["/usr/bin/security", "add-trusted-cert"] }
        else { try fail("MUGSHOT_SIGN_TRUST_DOMAIN must be user or admin") }
        try run(trust + ["-r", "trustRoot", "-p", "codeSign", home.appendingPathComponent("certificate.pem").path])
        valid = try run(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning", keychain.path]).out
        if !valid.contains(fp) { try fail("The local code-signing certificate is not trusted; complete the native macOS authorization") }
    }
}
func identity() throws -> ([String: String], String?, String) {
    let manifest = home.appendingPathComponent("identity.json"), keychain = home.appendingPathComponent("identity.keychain-db"), passwordFile = home.appendingPathComponent("keychain-password")
    if fm.fileExists(atPath: manifest.path) {
        let d = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as! [String: String]
        guard fm.fileExists(atPath: keychain.path), fm.fileExists(atPath: passwordFile.path) else { try fail("Signing identity is incomplete. Restore its keychain and password; do not regenerate it.") }
        try ensureTrusted(d, keychain); return (d, keychain.path, try text(passwordFile).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    if try fm.fileExists(atPath: home.path) && !fm.contentsOfDirectory(atPath: home.path).isEmpty { try fail("Signing directory is incomplete. Recover it before creating another identity.") }
    if fm.fileExists(atPath: "/Applications/Mugshot.app") && env["MUGSHOT_SIGNING_HOME"] == nil { let r = try run(["/usr/bin/codesign", "-dv", "/Applications/Mugshot.app"], check: false); if r.err.contains("Authority=\(name)") { try fail("The installed app already uses the local certificate. Restore its signing keychain instead of replacing its identity.") } }
    try fm.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
    var bytes = [UInt8](repeating: 0, count: 40); guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { try fail("Secure random generation failed") }
    let password = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    try write(password, passwordFile)
    let cert = home.appendingPathComponent("certificate.pem")
    try temporary("mugshot-signing-") { stage in
        let config = stage.appendingPathComponent("openssl.cnf"), key = stage.appendingPathComponent("key.pem"), p12 = stage.appendingPathComponent("identity.p12")
        try write("[req]\nprompt = no\ndistinguished_name = subject\nx509_extensions = codesign\n[subject]\nCN = Mugshot Local Development\nO = Mugshot Local Development\n[codesign]\nbasicConstraints = critical,CA:FALSE\nkeyUsage = critical,digitalSignature\nextendedKeyUsage = critical,codeSigning\nsubjectKeyIdentifier = hash\n", config)
        try run(["/usr/bin/openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650", "-config", config.path, "-keyout", key.path, "-out", cert.path]); try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        try run(["/usr/bin/openssl", "pkcs12", "-export", "-inkey", key.path, "-in", cert.path, "-out", p12.path, "-passout", "file:\(passwordFile.path)"]); try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12.path)
        try run(["/usr/bin/security", "create-keychain", "-p", password, keychain.path], secret: password)
        try run(["/usr/bin/security", "set-keychain-settings", "-lut", "21600", keychain.path])
        try run(["/usr/bin/security", "unlock-keychain", "-p", password, keychain.path], secret: password)
        try run(["/usr/bin/security", "import", p12.path, "-k", keychain.path, "-P", password, "-x", "-T", "/usr/bin/codesign"], secret: password)
        try run(["/usr/bin/security", "set-key-partition-list", "-S", "apple-tool:,apple:", "-s", "-k", password, keychain.path], secret: password)
    }
    let result = try run(["/usr/bin/openssl", "x509", "-in", cert.path, "-noout", "-fingerprint", "-sha1"]).out
    let fp = String(result.split(separator: "=", maxSplits: 1)[1]).trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ":", with: "")
    let d = ["name": name, "fingerprint": fp]; let json = "{\n  \"name\": \"\(name)\",\n  \"fingerprint\": \"\(fp)\"\n}\n"; try write(json, manifest); try ensureTrusted(d, keychain); return (d, keychain.path, password)
}
func externalIdentity() throws -> ([String: String], String?)? {
    guard let selected = env["LOCAL_SIGN_IDENTITY"], !selected.isEmpty else { return nil }
    if selected == "-" { try fail("Ad-hoc signing is disabled: use the persistent local certificate or an explicit signing identity") }
    var args = ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"]; let keychain = env["LOCAL_SIGN_KEYCHAIN"]; if let k = keychain, !k.isEmpty { args.append(k) }
    let found = matches("[0-9]+\\) ([A-Fa-f0-9]{40}) \"([^\"]+)\"", try run(args).out).filter { selected.lowercased() == $0[1].lowercased() || selected == $0[2] }
    // The same certificate may sit in several keychains; only different ones are ambiguous.
    guard Set(found.map { $0[1].uppercased() }).count == 1 else { try fail("LOCAL_SIGN_IDENTITY must name exactly one valid certificate") }; return (["fingerprint": found[0][1], "name": found[0][2]], keychain)
}
func sign(_ path: String, reference: String?, migration: Bool) throws {
    let app = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
    guard app.lastPathComponent == "Mugshot.app", fm.fileExists(atPath: app.appendingPathComponent("Contents/MacOS/Mugshot").path) else { try fail("Expected a complete Mugshot.app bundle") }
    if app.path.hasPrefix("/Applications/") { try fail("Stage the app outside Applications before signing, then install the verified package") }
    let external = try externalIdentity(); let data: [String: String]; let keychain: String?
    if let e = external { (data, keychain) = e } else { let (d, k, password) = try identity(); data = d; keychain = k; try run(["/usr/bin/security", "unlock-keychain", "-p", password, k!], secret: password) }
    let fp = data["fingerprint"]!, expected = "identifier \"us.myong.mugshot\" and certificate leaf = H\"\(data["fingerprint"]!)\""
    let ref = try reference.map { try requirement($0) }
    if let ref = ref, !ref.contains("cdhash "), external == nil, !ref.lowercased().contains(fp.lowercased()) { try fail("The reference app uses a different signing certificate. Keep that identity; explicit migration is required.") }
    var common = ["/usr/bin/codesign", "--force", "--timestamp=none", "--sign", fp]
    if external != nil && data["name"]!.hasPrefix("Developer ID Application:") { common = ["/usr/bin/codesign", "--force", "--timestamp", "--options", "runtime", "--sign", fp] }
    if let k = keychain, !k.isEmpty { common += ["--keychain", k] }
    let main = app.appendingPathComponent("Contents/MacOS/Mugshot"); var bundles = [URL]()
    if let e = fm.enumerator(at: app, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]) {
        for case let p as URL in e {
            let v = try p.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]); if v.isSymbolicLink == true { e.skipDescendants(); continue }
            if v.isDirectory == true { if ["app", "xpc", "framework", "bundle"].contains(p.pathExtension) { bundles.append(p) }; continue }
            if try p != main && (run(["/usr/bin/file", "-b", p.path]).out).contains("Mach-O") { if p.path.hasSuffix("/Contents/Resources/faceid/faceid") { try run(common + (common.contains("runtime") ? [] : ["--options", "runtime"]) + ["--identifier", "faceid", "--entitlements", root.appendingPathComponent("packaging/engine-entitlements.plist").path, p.path]) } else { try run(common + ["--preserve-metadata=entitlements", p.path]) } }
        }
    }
    for b in bundles.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) { try run(common + ["--preserve-metadata=entitlements", b.path]) }
    var rootArgs = common + ["--entitlements", root.appendingPathComponent("packaging/entitlements.plist").path]
    if external == nil { rootArgs += ["--requirements", "=designated => " + expected] }
    if let profile = env["MUGSHOT_PROFILE"], !profile.isEmpty {
        guard external != nil, data["name"]!.hasPrefix("Developer ID Application:") else { try fail("A CloudKit build requires Developer ID Application") }
        try temporary("mugshot-entitlements-") { temp in let ent = temp.appendingPathComponent("app.plist"); try run(["/usr/bin/env", "LOCAL_SIGN_IDENTITY=" + fp, "swift", root.appendingPathComponent("scripts/peer-profile.swift").path, app.path, ent.path]); try run(common + ["--entitlements", ent.path, app.path]) }
    } else { try run(rootArgs + [app.path]) }
    try run(["/usr/bin/env", "swift", root.appendingPathComponent("scripts/bundle-permissions.swift").path, "--fix", app.path])
    try run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R", "=" + expected, app.path])
    if let ref = ref, !ref.contains("cdhash ") {
        let compatible = try run(["/usr/bin/codesign", "--verify", "--strict", "-R", "=" + ref, app.path], check: false)
        if compatible.code != 0 {
            let local = (try? JSONSerialization.jsonObject(with: Data(contentsOf: home.appendingPathComponent("identity.json")))) as? [String: String] ?? [:]
            let old = "identifier \"us.myong.mugshot\" and certificate leaf = H\"\(local["fingerprint"] ?? "")\""
            let developer = try run(["/usr/bin/codesign", "--verify", "--strict", "-R", "=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists", app.path], check: false)
            guard migration, external != nil, developer.code == 0, ref.lowercased() == old.lowercased() else { try fail("Signing identity changed. Only an explicit local-development to Developer ID migration is allowed.") }
            print("Explicit local-development to Developer ID migration; Installer will request fresh consent once.")
        }
    }
    print("Signed with persistent local identity: \(fp)")
}
umask(0o077)
do {
    var args = Array(CommandLine.arguments.dropFirst())
    if args.contains("--help") || args.contains("-h") { print("usage: local-signing.swift {init,sign} ...\nsign app [--reference APP] [--allow-development-migration]"); exit(0) }
    guard let command = args.first else { try fail("usage: local-signing.swift {init,sign} ...") }; args.removeFirst()
    if command == "init" && args.isEmpty { let data = try externalIdentity()?.0 ?? identity().0; print("Persistent local identity ready: \(data["fingerprint"]!)") }
    else if command == "sign" {
        var ref: String?, migration = false; var positional = [String](); var i = 0
        while i < args.count { if args[i] == "--reference" { i += 1; guard i < args.count else { try fail("--reference requires an argument") }; ref = args[i] } else if args[i] == "--allow-development-migration" { migration = true } else if args[i].hasPrefix("-") { try fail("Unknown argument: \(args[i])") } else { positional.append(args[i]) }; i += 1 }
        guard positional.count == 1 else { try fail("sign requires app") }; try sign(positional[0], reference: ref, migration: migration)
    } else { try fail("usage: local-signing.swift {init,sign} ...") }
} catch { fputs("\((error as NSError).domain)\n", stderr); exit(1) }
