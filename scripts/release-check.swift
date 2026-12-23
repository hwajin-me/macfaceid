import Foundation
func require(_ ok: Bool, _ message: String) { if !ok { fputs(message + "\n", stderr); exit(1) } }
let a = CommandLine.arguments
func json(_ data: Data) throws -> Any { try JSONSerialization.jsonObject(with: data) }
func xml(_ path: String) throws -> XMLDocument { try XMLDocument(contentsOf: URL(fileURLWithPath: path)) }
func nodes(_ doc: XMLDocument, _ path: String) throws -> [XMLNode] { try doc.nodes(forXPath: path) }
switch a[1] {
case "ci":
 let rows = try json(FileHandle.standardInput.readDataToEndOfFile()) as! [[String: Any]]
 require(rows.contains { $0["status"] as? String == "completed" && $0["conclusion"] as? String == "success" }, "No successful CI run for this exact commit")
case "draft":
 let row = try json(FileHandle.standardInput.readDataToEndOfFile()) as! [String: Any]
 require(row["isDraft"] as? Bool == true && row["targetCommitish"] as? String == a[2], "Release must be a draft for this source commit")
case "notary":
 let row = try json(Data(contentsOf: URL(fileURLWithPath: a[2]))) as! [String: Any]
 print(row["status"] ?? "", row["id"] ?? "")
 require(row["status"] as? String == "Accepted", "Not accepted; inspect the submission log")
case "entitlements":
 let row = try PropertyListSerialization.propertyList(from: FileHandle.standardInput.readDataToEndOfFile(), format: nil) as! [String: Any]
 require((row["com.apple.developer.icloud-services"] as? [String] ?? []).contains("CloudKit") && row["com.apple.developer.icloud-container-environment"] as? String == "Production", "Production CloudKit entitlement required")
case "monotonic":
 // The feed of the latest public release; none exists before the first one.
 guard FileManager.default.fileExists(atPath: a[3]) else { break }
 let doc = try xml(a[3])
 let versions = try nodes(doc, "//*[local-name()='version']").compactMap { Int($0.stringValue ?? "") }
 require(Int(a[2])! > (versions.max() ?? 0), "Build number must increase")
case "appcast":
 let doc = try xml(a[2])
 require(try nodes(doc, "//item/*[local-name()='version']").first?.stringValue == a[4], "Wrong build")
 require(try nodes(doc, "//item/*[local-name()='shortVersionString']").first?.stringValue == a[3], "Wrong version")
 let e = try nodes(doc, "//item/enclosure").first as! XMLElement
 let size = try FileManager.default.attributesOfItem(atPath: "dist/Mugshot.dmg")[.size] as! NSNumber
 require(e.attribute(forName: "length")?.stringValue == size.stringValue, "Wrong DMG length")
 let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: "dist/Mugshot.app/Contents/Info.plist")), format: nil) as! [String: Any]
 let p = Process(); p.executableURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/dist/verify-update")
 p.arguments = ["dist/Mugshot.dmg", info["SUPublicEDKey"] as! String, e.attributes!.first { $0.localName == "edSignature" }!.stringValue!]
 try p.run(); p.waitUntilExit(); require(p.terminationStatus == 0, "Update signature failed")
case "notes":
 let text = try String(contentsOfFile: ".github/assets/CHANGELOG.md", encoding: .utf8)
 let pattern = "(?ms)^## \\[" + NSRegularExpression.escapedPattern(for: a[2]) + "\\].*?\\n(.*?)(?=^## \\[|\\z)"
 let re = try NSRegularExpression(pattern: pattern)
 guard let match = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let range = Range(match.range(at: 1), in: text) else { fatalError("Missing release changelog") }
 try (text[range].trimmingCharacters(in: .whitespacesAndNewlines) + "\n").write(toFile: "dist/release-notes.md", atomically: true, encoding: .utf8)
default: fatalError("Unknown release check")
}
