import Foundation
import CryptoKit
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
func fail(_ s: String) throws { throw NSError(domain: s, code: 1) }
func prepare(_ app: URL?, _ fingerprint: String, _ output: URL?) throws {
    guard let name = ProcessInfo.processInfo.environment["MUGSHOT_PROFILE"] else { try fail("MUGSHOT_PROFILE is required"); return }
    let path = (name as NSString).expandingTildeInPath
    let raw = try Data(contentsOf: URL(fileURLWithPath: path))
    let p = Process(), out = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/security"); p.arguments = ["cms", "-D", "-i", path]; p.standardOutput = out
    try p.run(); let decoded = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    guard p.terminationStatus == 0 else { try fail("security cms failed"); return }
    guard try Data(contentsOf: URL(fileURLWithPath: path)) == raw else { try fail("Profile changed while validating"); return }
    let profile = try PropertyListSerialization.propertyList(from: decoded, format: nil) as! [String: Any]
    guard let grants = profile["Entitlements"] as? [String: Any], let team = (profile["TeamIdentifier"] as? [String])?.first else { try fail("Malformed profile"); return }
    let identifier = team + ".us.myong.mugshot", container = "iCloud.us.myong.mugshot"
    func permits(_ k: String, _ v: String) -> Bool { let a = grants[k] as? [String] ?? (grants[k] as? String).map { [$0] } ?? []; return a.contains(v) || a.contains("*") }
    let checks: [(Bool, String)] = [
        (profile["ProvisionsAllDevices"] as? Bool == true, "Developer ID distribution profile required"),
        ((profile["ExpirationDate"] as? Date ?? .distantPast) > Date(), "Expired profile"),
        (!(grants["com.apple.security.get-task-allow"] as? Bool ?? false) && !(grants["get-task-allow"] as? Bool ?? false), "Development profile"),
        (grants["com.apple.application-identifier"] as? String == identifier, "Unexpected App ID"),
        (grants["com.apple.developer.team-identifier"] as? String == team, "Unexpected team"),
        ((grants["com.apple.developer.icloud-container-identifiers"] as? [String] ?? []).contains(container), "Missing Mugshot container"),
        (permits("com.apple.developer.icloud-services", "CloudKit"), "CloudKit not granted"),
        (permits("com.apple.developer.icloud-container-environment", "Production"), "Production not granted"),
        ((profile["DeveloperCertificates"] as? [Data] ?? []).contains { Insecure.SHA1.hash(data: $0).map { String(format: "%02x", $0) }.joined() == fingerprint.lowercased() }, "Selected Application certificate is not in profile")]
    for (ok, reason) in checks where !ok { try fail(reason) }
    if let app = app, let output = output {
        var ent = try PropertyListSerialization.propertyList(from: Data(contentsOf: root.appendingPathComponent("packaging/entitlements.plist")), format: nil) as! [String: Any]
        ent.merge(["com.apple.application-identifier": identifier, "com.apple.developer.team-identifier": team, "com.apple.developer.icloud-container-identifiers": [container], "com.apple.developer.icloud-services": ["CloudKit"], "com.apple.developer.icloud-container-environment": "Production"]) { _, new in new }
        try raw.write(to: app.appendingPathComponent("Contents/embedded.provisionprofile"))
        try PropertyListSerialization.data(fromPropertyList: ent, format: .xml, options: 0).write(to: output)
    }
}
do {
    guard let fp = ProcessInfo.processInfo.environment["LOCAL_SIGN_IDENTITY"] else { try fail("LOCAL_SIGN_IDENTITY is required"); exit(1) }
    let args = Array(CommandLine.arguments.dropFirst())
    try prepare(args.count == 2 ? URL(fileURLWithPath: args[0]) : nil, fp, args.count == 2 ? URL(fileURLWithPath: args[1]) : nil)
    print("Developer ID profile matches the application, certificate and production CloudKit container")
} catch { fputs("\((error as NSError).domain)\n", stderr); exit(1) }
