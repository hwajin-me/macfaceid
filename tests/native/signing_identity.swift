import Foundation
@main struct SigningIdentityTests {
 static func main() throws {
  let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent("signing-tests-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true); defer { try? fm.removeItem(at: root) }
  func run(_ args: [String], _ extra: [String: String] = [:]) throws -> (Int32, String) {
   let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
   var env = ProcessInfo.processInfo.environment; env.removeValue(forKey: "LOCAL_SIGN_IDENTITY"); env.merge(extra) { _, b in b }; p.environment = env
   let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe; try p.run(); let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); return (p.terminationStatus, String(decoding: d, as: UTF8.self))
  }
  let tool = ["swift", "scripts/local-signing.swift"]
  let reject = try run(tool + ["init"], ["LOCAL_SIGN_IDENTITY": "-"])
  precondition(reject.0 != 0 && reject.1.contains("Ad-hoc signing is disabled"), reject.1)
  let home = root.appendingPathComponent("signing"); try fm.createDirectory(at: home, withIntermediateDirectories: true)
  let marker = ["name": "Mugshot Local Development", "fingerprint": String(repeating: "A", count: 40)]
  let data = try JSONSerialization.data(withJSONObject: marker); let manifest = home.appendingPathComponent("identity.json"); try data.write(to: manifest)
  let missing = try run(tool + ["init"], ["MUGSHOT_SIGNING_HOME": home.path])
  precondition(missing.0 != 0 && missing.1.contains("Restore"), missing.1)
  let after = try Data(contentsOf: manifest); precondition(after == data)
  // Full signing tests are explicitly opt-in: the default suite must not create or trust identities.
  guard ProcessInfo.processInfo.environment["MUGSHOT_TEST_REAL_SIGNING"] == "1" else { print("PASS signing refusal/identity preservation; SKIP real signing (MUGSHOT_TEST_REAL_SIGNING=1)"); return }
  func fixture(_ name: String) throws -> URL {
   let app = root.appendingPathComponent(name + "/Mugshot.app")
   try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
   try fm.createDirectory(at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
   try fm.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Mugshot").path)
   let plist: [String: Any] = ["CFBundleIdentifier": "us.myong.mugshot", "CFBundleExecutable": "Mugshot", "CFBundleName": "Mugshot", "CFBundlePackageType": "APPL"]
   try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
   try name.write(to: app.appendingPathComponent("Contents/Resources/hud.txt"), atomically: false, encoding: .utf8); return app
  }
  if let developer = ProcessInfo.processInfo.environment["MUGSHOT_TEST_DEVELOPER_ID"] {
   let local = try fixture("local"), release = try fixture("release"), successor = try fixture("successor")
   let initial = try run(tool + ["sign", local.path]); precondition(initial.0 == 0, initial.1)
   let env = ["LOCAL_SIGN_IDENTITY": developer]
   let args = tool + ["sign", release.path, "--reference", local.path]
   let refused = try run(args, env); precondition(refused.0 != 0)
   let migrated = try run(args + ["--allow-development-migration"], env)
   precondition(migrated.0 == 0 && migrated.1.contains("Explicit local-development to Developer ID migration"), migrated.1)
   let next = try run(tool + ["sign", successor.path, "--reference", release.path], env); precondition(next.0 == 0, next.1)
   let r1 = try requirement(release), r2 = try requirement(successor); precondition(r1 == r2)
  }
  let first = try fixture("first"), second = try fixture("second")
  func requirement(_ app: URL) throws -> String {
   let r = try run(["codesign", "-d", "-r-", app.path]); precondition(r.0 == 0, r.1)
   return r.1.components(separatedBy: "\n").first { $0.contains("designated =>") }!.components(separatedBy: "designated => ").last!
  }
  for app in [first, second] { let r = try run(["codesign", "--force", "--sign", "-", app.path]); precondition(r.0 == 0, r.1) }
  let old = try requirement(first); let mismatch = try run(["codesign", "--verify", "-R", "=" + old, second.path]); precondition(mismatch.0 != 0)
  for app in [first, second] {
   let r = try run(tool + ["sign", app.path] + (app == second ? ["--reference", first.path] : [])); precondition(r.0 == 0, r.1)
   let mode = try fm.attributesOfItem(atPath: app.appendingPathComponent("Contents/_CodeSignature/CodeResources").path)[.posixPermissions] as! NSNumber; precondition(mode.intValue & 4 != 0)
  }
  let initialized = try run(tool + ["init"]); precondition(initialized.0 == 0, initialized.1)
  let fingerprint = initialized.1.split(whereSeparator: { $0.isWhitespace }).last!
  let initializedAgain = try run(tool + ["init"]); precondition(initializedAgain.0 == 0 && initializedAgain.1.contains(fingerprint))
  let certCheck = try run(["codesign", "--verify", "-R", "=certificate leaf = H\"\(fingerprint)\"", second.path]); precondition(certCheck.0 == 0, certCheck.1)
  let signingHome = ProcessInfo.processInfo.environment["MUGSHOT_SIGNING_HOME"] ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Mugshot/Signing").path
  let password = URL(fileURLWithPath: signingHome).appendingPathComponent("keychain-password")
  let mode = try fm.attributesOfItem(atPath: password.path)[.posixPermissions] as! NSNumber; precondition(mode.intValue == 0o600)
  let one = try requirement(first), two = try requirement(second); precondition(one == two && !one.contains("cdhash "))
  let verify = try run(["codesign", "--verify", "--deep", "--strict", "-R", "=" + one, second.path]); precondition(verify.0 == 0, verify.1)
  try "unsigned tampering".write(to: second.appendingPathComponent("Contents/Resources/hud.txt"), atomically: false, encoding: .utf8)
  let tampered = try run(["codesign", "--verify", "--deep", "--strict", second.path]); precondition(tampered.0 != 0)
  print("PASS stable identity, resource seal, readable signature")
 }
}
