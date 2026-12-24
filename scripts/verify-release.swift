import Foundation
import CryptoKit
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
func fail(_ s: String) throws -> Never { throw NSError(domain: s, code: 1) }
@discardableResult func run(_ args: [String]) throws -> String {
    let p = Process(), out = Pipe(), err = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args; p.standardOutput = out; p.standardError = err
    // Drain both streams concurrently to avoid pipe-buffer deadlocks.
    let group = DispatchGroup(); let lock = NSLock(); var a = Data(), b = Data()
    try p.run()
    group.enter(); DispatchQueue.global().async { let d = out.fileHandleForReading.readDataToEndOfFile(); lock.lock(); a = d; lock.unlock(); group.leave() }
    group.enter(); DispatchQueue.global().async { let d = err.fileHandleForReading.readDataToEndOfFile(); lock.lock(); b = d; lock.unlock(); group.leave() }
    p.waitUntilExit(); group.wait()
    let stdout = String(decoding: a, as: UTF8.self), stderr = String(decoding: b, as: UTF8.self)
    if p.terminationStatus != 0 { try fail("\((args[0] as NSString).lastPathComponent): \((stderr.isEmpty ? stdout : stderr).suffix(1800))") }
    return stdout + stderr
}
func digest(_ p: URL) throws -> String { let f = try FileHandle(forReadingFrom: p); defer { try? f.close() }; var h = SHA256(); while true { let d = try f.read(upToCount: 1048576) ?? Data(); if d.isEmpty { break }; h.update(data: d) }; return h.finalize().map { String(format: "%02x", $0) }.joined() }
func temporary(_ prefix: String, _ body: (URL) throws -> Void) throws { let u = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString); try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: u) }; try body(u) }
func validate(_ version: String, _ build: String, _ commit: String) throws -> [String: Any] {
    let dist = root.appendingPathComponent("dist"), app = dist.appendingPathComponent("Mugshot.app"), dmg = dist.appendingPathComponent("Mugshot.dmg"), pkg = dist.appendingPathComponent("Mugshot.pkg")
    let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")), format: nil) as! [String: Any]
    guard info["CFBundleShortVersionString"] as? String == version, info["CFBundleVersion"] as? String == build else { try fail("Artifact version/build differs from the requested release") }
    try run(["codesign", "--verify", "--deep", "--strict", "-R", "=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists", app.path])
    let details = try run(["codesign", "-dv", "--verbose=4", app.path])
    guard details.contains("runtime"), details.contains("Timestamp=") else { try fail("Release app requires hardened runtime and a secure timestamp") }
    guard let teamLine = details.split(separator: "\n").first(where: { $0.hasPrefix("TeamIdentifier=") }) else { try fail("Missing TeamIdentifier") }
    let team = String(teamLine.dropFirst(15))
    for relative in ["Contents/MacOS/mugshotctl", "Contents/MacOS/MugshotHelper", "Contents/Resources/pam/pam_faceid.so", "Contents/Resources/authorization/MugshotAuth.bundle", "Contents/Resources/faceid/faceid"] {
        let text = try run(["codesign", "-dv", "--verbose=4", app.appendingPathComponent(relative).path])
        guard text.contains("TeamIdentifier=\(team)"), text.contains("Timestamp=") else { try fail("\(relative) is not timestamped and signed by the release team") }
        if !relative.hasSuffix(".so") && !relative.hasSuffix(".bundle") && !text.contains("runtime") { try fail("\(relative) lacks the hardened runtime") }
    }
    let ent = try run(["codesign", "-d", "--entitlements", "-", "--xml", app.appendingPathComponent("Contents/Resources/faceid/faceid").path])
    if ent.contains("allow-dyld-environment-variables") { try fail("the engine must not accept DYLD_* variables (its socket answers sudo)") }
    func permissions(_ p: URL) throws { try run(["swift", root.appendingPathComponent("scripts/bundle-permissions.swift").path, p.path]) }
    // Stapling can add a ticket outside the sealed resources. Compare the
    // signed manifest, application identity and metadata as well as the main file.
    func checkPayload(_ payload: URL) throws {
        for item in ["Contents/Info.plist", "Contents/_CodeSignature/CodeResources"] {
            guard try digest(payload.appendingPathComponent(item)) == digest(app.appendingPathComponent(item))
            else { try fail("Installer or disk image has different signed contents: " + item) }
        }
    }
    try permissions(app)
    for (artifact, kind) in [(app, "exec"), (dmg, "open"), (pkg, "install")] {
        try run(["xcrun", "stapler", "validate", artifact.path]); var args = ["spctl", "-a", "-vv", "-t", kind]; if kind == "open" { args += ["--context", "context:primary-signature"] }; try run(args + [artifact.path])
    }
    let sha = try digest(app.appendingPathComponent("Contents/MacOS/Mugshot"))
    try temporary("mugshot-dmg-verify-") { mount in
        try run(["hdiutil", "attach", dmg.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path])
        do { let payload = mount.appendingPathComponent("Mugshot.app"); try checkPayload(payload); try run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", payload.path]); if try digest(payload.appendingPathComponent("Contents/MacOS/Mugshot")) != sha { try fail("DMG contains a different executable") } } catch { try? run(["hdiutil", "detach", mount.path]); throw error }
        try run(["hdiutil", "detach", mount.path])
    }
    let signature = try run(["pkgutil", "--check-signature", pkg.path])
    guard signature.range(of: "Developer ID Installer: .*\\(" + NSRegularExpression.escapedPattern(for: team) + "\\)", options: .regularExpression) != nil else { try fail("Package must use the same Developer ID team as the app") }
    try temporary("mugshot-release-verify-") { folder in
        let expanded = folder.appendingPathComponent("package"), payload = expanded.appendingPathComponent("app.pkg/Payload/Applications/Mugshot.app")
        try run(["pkgutil", "--expand-full", pkg.path, expanded.path]); try permissions(payload); try checkPayload(payload); try run(["codesign", "--verify", "--deep", "--strict", payload.path])
        if try digest(payload.appendingPathComponent("Contents/MacOS/Mugshot")) != sha { try fail("Package contains a different executable") }
        for asset in ["pam/pam_faceid.so", "authorization/MugshotAuth.bundle/Contents/MacOS/MugshotAuth"] { if try digest(expanded.appendingPathComponent("sudo.pkg/Scripts/" + asset)) != digest(payload.appendingPathComponent("Contents/Resources/" + asset)) { try fail("Installer helper differs from signed app: \(asset)") } }
        let ctl = try digest(payload.appendingPathComponent("Contents/MacOS/mugshotctl"))
        for script in ["app.pkg/Scripts/preinstall", "app.pkg/Scripts/postinstall", "sudo.pkg/Scripts/postinstall"] { if try digest(expanded.appendingPathComponent(script)) != ctl { try fail("Installer step is not the signed mugshotctl: \(script)") } }
        if try String(contentsOf: expanded.appendingPathComponent("app.pkg/Scripts/expected-app-sha256"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) != sha { try fail("Installer payload verification metadata is stale") }
    }
    return ["version": version, "build": build, "commit": commit, "team": team, "app_sha256": sha, "artifacts": ["Mugshot.dmg": try digest(dmg), "Mugshot.pkg": try digest(pkg)]]
}
do {
    let args = Array(CommandLine.arguments.dropFirst()); if args.contains("--help") || args.contains("-h") { print("usage: verify-release.swift version build [--record]"); exit(0) }
    let positional = args.filter { $0 != "--record" }; guard positional.count == 2 else { try fail("usage: verify-release.swift version build [--record]") }
    let commit = try run(["git", "-C", root.path, "rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines), path = root.appendingPathComponent("dist/release-manifest.json")
    let previous = try? JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? NSDictionary
    let current = try validate(positional[0], positional[1], commit)
    if args.contains("--record") { var d = try JSONSerialization.data(withJSONObject: current, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]); d.append(10); try d.write(to: path); let a = current["artifacts"] as! [String: String]; try (["Mugshot.dmg", "Mugshot.pkg"].map { "\(a[$0]!)  \($0)" }.joined(separator: "\n") + "\n").write(to: root.appendingPathComponent("dist/SHA256SUMS"), atomically: true, encoding: .utf8) }
    else if previous != current as NSDictionary { try fail("Artifacts or source commit changed since verification; rebuild the release") }
    print("Release \(positional[0]) (\(positional[1])): signatures, notarization, Gatekeeper, payload and permissions verified")
} catch { fputs("\((error as NSError).domain)\n", stderr); exit(1) }
