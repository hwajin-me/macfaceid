import Foundation
import Darwin
let fm = FileManager.default
let args = Array(CommandLine.arguments.dropFirst())
if args.contains("--help") || args.contains("-h") { print("usage: bundle-permissions.swift [--fix] app\nNormalize staged app permissions"); exit(0) }
do {
    let names = args.filter { $0 != "--fix" }
    guard names.count == 1 else { throw NSError(domain: "Expected Mugshot.app", code: 1) }
    let app = URL(fileURLWithPath: names[0]).standardizedFileURL
    guard fm.fileExists(atPath: app.appendingPathComponent("Contents/MacOS/Mugshot").path) else { throw NSError(domain: "Expected Mugshot.app", code: 1) }
    if args.contains("--fix") && (app.resolvingSymlinksInPath().path == "/Applications" || app.resolvingSymlinksInPath().path.hasPrefix("/Applications/")) { throw NSError(domain: "Normalize a staged bundle, never the installed app", code: 1) }
    var paths = [app]
    if let e = fm.enumerator(at: app, includingPropertiesForKeys: [.isSymbolicLinkKey]) { for case let p as URL in e { if try p.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true { paths.append(p) } } }
    var failures = [String]()
    for p in paths {
        let a = try fm.attributesOfItem(atPath: p.path)
        var mode = (a[.posixPermissions] as! NSNumber).intValue
        let executable = a[.type] as? FileAttributeType == .typeDirectory || mode & 0o111 != 0
        if args.contains("--fix") { mode = (mode & ~0o022) | (executable ? 0o555 : 0o444); try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: p.path) }
        let expected = executable ? 0o005 : 0o004
        if mode & expected != expected || mode & 0o022 != 0 { failures.append("\(p == app ? "." : String(p.path.dropFirst(app.path.count + 1))): \(String(format: "%04o", mode))") }
    }
    if !failures.isEmpty { throw NSError(domain: "Bundle permissions unsafe after root installation:\n" + failures.prefix(20).joined(separator: "\n"), code: 1) }
    print("Bundle permissions: readable and executable by a non-owner")
} catch { fputs("\((error as NSError).domain)\n", stderr); exit(1) }
