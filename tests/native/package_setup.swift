import Foundation
import Darwin
@main struct PackageSetupTests {
 static func check(_ value: @autoclosure () throws -> Bool, _ message: String = "assertion failed") rethrows { let result = try value(); precondition(result, message) }
 static func main() throws {
  if geteuid() == 0 { print("SKIP redirected installer tests require non-root"); return }
  let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent("package-tests-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true); defer { try? fm.removeItem(at: root) }
  func run(_ args: [String]) throws -> (Int32, String) {
   let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
   let output = Pipe(); p.standardOutput = output; p.standardError = output; try p.run()
   let data = output.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); return (p.terminationStatus, String(decoding: data, as: UTF8.self))
  }
  let ctl = root.appendingPathComponent("mugshotctl").path
  let sources = ["PAMConfig", "AuthorizationRules", "SealEntry", "Guard", "SystemInstaller", "PackageScripts", "TokenIdentity", "TokenPairing", "FullUninstaller", "main"].map { "installer/\($0).swift" } + ["engine/Core/SealLimits.swift"]
  let build = try run(["swiftc", "-swift-version", "5"] + sources + ["-o", ctl]); check(build.0 == 0, build.1)
  func fixture(_ name: String, module: Bool = true) throws -> URL {
   let d = root.appendingPathComponent(name)
   for p in ["pam.d", "lib", "resources/pam"] { try fm.createDirectory(at: d.appendingPathComponent(p), withIntermediateDirectories: true) }
   try Data("auth include sudo_local\nauth required pam_opendirectory.so\n".utf8).write(to: d.appendingPathComponent("pam.d/sudo"))
   if module { try Data("fixture".utf8).write(to: d.appendingPathComponent("resources/pam/pam_faceid.so")) }; return d
  }
  func write(_ d: URL, _ p: String, _ s: String) throws { try s.write(to: d.appendingPathComponent(p), atomically: false, encoding: .utf8) }
  func read(_ d: URL, _ p: String) throws -> String { try String(contentsOf: d.appendingPathComponent(p), encoding: .utf8) }
  func ctlRun(_ d: URL, _ action: String, expected: Int32 = 0) throws -> String {
   let r = try run([ctl, action, "--sudo", "--pam-dir", d.appendingPathComponent("pam.d").path, "--module-dir", d.appendingPathComponent("lib").path, "--resources", d.appendingPathComponent("resources").path]); check(r.0 == expected, "\(d.lastPathComponent) \(action) expected \(expected), got \(r.0): \(r.1)"); return r.1
  }
  let sudoLine = "auth       sufficient     /usr/local/lib/pam/pam_faceid.so\n"
  for (i, marker) in ["", "#faceid# "].enumerated() {
   let d = try fixture("touch\(i)"), rule = "auth sufficient pam_tid.so\n"
   let base = "auth include sudo_local\n" + rule + "auth required pam_opendirectory.so\n"
   try write(d, "pam.d/sudo", base.replacingOccurrences(of: rule, with: marker + rule)); try write(d, "pam.d/sudo_local", "# local preference\n")
   for _ in 0..<2 { _ = try ctlRun(d, "install"); try check(try read(d, "pam.d/sudo") == base); try check(try read(d, "pam.d/sudo_local") == sudoLine + "# local preference\n") }
  }
  let ordered = try fixture("manual-order")
  let lead = "# tmux\nauth optional /opt/homebrew/lib/pam/pam_reattach.so ignore_ssh\n"
  let tid = "auth sufficient pam_tid.so\n"
  try write(ordered, "pam.d/sudo_local", lead + sudoLine + tid)
  for _ in 0..<2 {
   _ = try ctlRun(ordered, "install")
   let local = try read(ordered, "pam.d/sudo_local")
   check(local.hasPrefix(lead) && local.hasSuffix(sudoLine + tid))
  }
  _ = try ctlRun(ordered, "uninstall")
  try check(try read(ordered, "pam.d/sudo_local") == lead + tid)
  let invalid = try fixture("invalid-encoding")
  let localURL = invalid.appendingPathComponent("pam.d/sudo_local")
  let bytes = Data([35, 32, 0xff, 10]) + Data(lead.utf8)
  try bytes.write(to: localURL)
  _ = try ctlRun(invalid, "install", expected: 1)
  try check(try Data(contentsOf: localURL) == bytes)
  check(!fm.fileExists(atPath: invalid.appendingPathComponent("lib/pam_faceid.so").path))
  let blocked = try fixture("protected-sudo-local")
  let blockedLocal = blocked.appendingPathComponent("pam.d/sudo_local")
  try write(blocked, "pam.d/sudo_local", "# protected original\n")
  try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: blockedLocal.path)
  try write(blocked, "lib/pam_faceid.so", "previous module")
  let failure = try ctlRun(blocked, "install", expected: 1)
  check(!failure.contains("could not roll back"), "unchanged protected profile never rewritten on rollback")
  try check(try read(blocked, "pam.d/sudo_local") == "# protected original\n")
  try check(try read(blocked, "lib/pam_faceid.so") == "previous module")
  try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blockedLocal.path)
  try write(blocked, "pam.d/sudo_local", sudoLine)
  try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: blockedLocal.path)
  _ = try ctlRun(blocked, "install")
  try check(try fm.attributesOfItem(atPath: blockedLocal.path)[.posixPermissions] as? Int == 0o444,
            "unchanged protected profile retains its mode")
  let legacy = try fixture("main-profile-reference")
  try write(legacy, "pam.d/sudo", sudoLine + "auth required pam_opendirectory.so\n")
  try write(legacy, "lib/pam_faceid.so", "previous module")
  _ = try ctlRun(legacy, "uninstall", expected: 1)
  try check(try read(legacy, "lib/pam_faceid.so") == "previous module",
            "uninstall retains a module directly referenced by sudo")

  let incomplete = try fixture("missing-installed-module")
  try write(incomplete, "pam.d/sudo_local", sudoLine)
  let status = try run([ctl, "status", "--json", "--pam-dir", incomplete.appendingPathComponent("pam.d").path,
                        "--module-dir", incomplete.appendingPathComponent("lib").path,
                        "--resources", incomplete.appendingPathComponent("resources").path])
  let health = try JSONSerialization.jsonObject(with: Data(status.1.utf8)) as? [String: Any]
  check(status.0 == 0 && health?["pamModuleCurrent"] as? Bool == false
        && health?["componentsCurrent"] as? Bool == false, "a missing referenced module is out of date")
  let noInclude = try fixture("include"), original = "# sudo\nauth sufficient pam_smartcard.so\nauth required pam_opendirectory.so\n"
  try write(noInclude, "pam.d/sudo", original); _ = try ctlRun(noInclude, "install")
  try check(try read(noInclude, "pam.d/sudo") == "# sudo\nauth       include        sudo_local\n" + original.split(separator: "\n", maxSplits: 1).last! + "")
  try check(try read(noInclude, "pam.d/sudo.bak-faceid") == original)
  let odd = try fixture("odd"), oddText = "# no auth rules at all\naccount required pam_permit.so\n"
  try write(odd, "pam.d/sudo", oddText); try check(try ctlRun(odd, "install", expected: 1).contains("unexpected layout")); try check(try read(odd, "pam.d/sudo") == oddText)
  check(!fm.fileExists(atPath: odd.appendingPathComponent("pam.d/sudo_local").path))
  check(!fm.fileExists(atPath: odd.appendingPathComponent("lib/pam_faceid.so").path))
  for name in ["missing-sudo", "invalid-sudo", "odd-upgrade"] {
   let d = try fixture(name), profile = d.appendingPathComponent("pam.d/sudo")
   try write(d, "lib/pam_faceid.so", "old module")
   try write(d, "pam.d/sudo_local", "# original\n")
   if name == "missing-sudo" { try fm.removeItem(at: profile) }
   else if name == "invalid-sudo" { try bytes.write(to: profile) }
   else { try write(d, "pam.d/sudo", oddText) }
   _ = try ctlRun(d, "install", expected: 1)
   try check(try read(d, "lib/pam_faceid.so") == "old module")
   try check(try read(d, "pam.d/sudo_local") == "# original\n")
  }
  let retry = try fixture("touch-id-retry")
  let main = retry.appendingPathComponent("pam.d/sudo"), folder = main.deletingLastPathComponent()
  try write(retry, "pam.d/sudo", "auth include sudo_local\n#faceid# auth sufficient pam_tid.so\nauth required pam_opendirectory.so\n")
  try write(retry, "lib/pam_faceid.so", "installed")
  try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: main.path)
  try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
  do {
   defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
   _ = try ctlRun(retry, "uninstall", expected: 1)
   try check(try read(retry, "lib/pam_faceid.so") == "installed")
  }
  for name in ["lib/pam_faceid.so.new", "pam.d/.mugshot-pam.ABC123", "pam.d/.mugshot-pam.KEEP-ME"] {
   try write(retry, name, "fixture")
  }
  for _ in 0..<2 { _ = try ctlRun(retry, "uninstall") }
  try check(try !read(retry, "pam.d/sudo").contains("#faceid#"))
  check(!fm.fileExists(atPath: retry.appendingPathComponent("lib/pam_faceid.so.new").path))
  check(!fm.fileExists(atPath: retry.appendingPathComponent("pam.d/.mugshot-pam.ABC123").path))
  try check(try read(retry, "pam.d/.mugshot-pam.KEEP-ME") == "fixture")
  let missing = try fixture("missing", module: false); _ = try ctlRun(missing, "install", expected: 1); check(!fm.fileExists(atPath: missing.appendingPathComponent("pam.d/sudo_local").path))
  let remove = try fixture("remove")
  try write(remove, "pam.d/sudo", "auth include sudo_local\n#faceid# auth sufficient pam_tid.so\nauth required pam_opendirectory.so\n")
  try write(remove, "pam.d/sudo_local", sudoLine + "# keep me\n"); try write(remove, "lib/pam_faceid.so", "old")
  _ = try ctlRun(remove, "uninstall"); try check(try read(remove, "pam.d/sudo_local") == "# keep me\n"); try check(try read(remove, "pam.d/sudo").contains("\nauth sufficient pam_tid.so\n")); check(!fm.fileExists(atPath: remove.appendingPathComponent("lib/pam_faceid.so").path))
  let screensaver = "# screensaver: auth account\nauth       optional       pam_krb5.so use_first_pass use_kcminit\nauth       required       pam_opendirectory.so use_first_pass nullok\naccount    required       pam_opendirectory.so\naccount    sufficient     pam_self.so\naccount    required       pam_group.so no_warn group=admin,wheel fail_safe\naccount    required       pam_group.so no_warn deny group=admin,wheel ruser fail_safe\n"
  let d = try fixture("screen"); try write(d, "pam.d/screensaver", screensaver); try write(d, "pam.d/sudo", "auth include sudo_local\nauth required pam_opendirectory.so\n")
  let expected = screensaver.replacingOccurrences(of: "auth       required       pam_opendirectory.so use_first_pass nullok\n", with: "auth       sufficient     /usr/local/lib/pam/pam_faceid.so lock\nauth       required       pam_opendirectory.so use_first_pass nullok\n")
  for _ in 0..<2 { _ = try ctlRun(d, "install"); try check(try read(d, "pam.d/screensaver") == expected); try check(try read(d, "pam.d/screensaver.bak-faceid") == screensaver) }
  for _ in 0..<2 { _ = try ctlRun(d, "uninstall"); try check(try read(d, "pam.d/screensaver") == screensaver) }
  for (name, content, action, readonly) in [("malformed", "# broken\naccount required pam_group.so\n", "install", false), ("readonly", "auth optional pam_krb5.so\nauth required pam_opendirectory.so nullok\naccount required pam_opendirectory.so\n", "install", true), ("safe", "auth required pam_opendirectory.so\naccount required pam_opendirectory.so\n", "uninstall", false)] {
   let f = try fixture(name); try write(f, "pam.d/screensaver", content)
   if readonly { try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.appendingPathComponent("pam.d/screensaver").path) }
   _ = try ctlRun(f, action, expected: readonly ? 1 : 0); try check(try read(f, "pam.d/screensaver") == content)
   // A failed install is rolled back whole: no backup of its own is left behind.
   if readonly { check(!fm.fileExists(atPath: f.appendingPathComponent("pam.d/screensaver.bak-faceid").path)) }
  }
  print("PASS package setup")
 }
}
