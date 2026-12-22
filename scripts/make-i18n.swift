import Foundation
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
func quoted(_ s: String) -> String { String(data: try! JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed, .withoutEscapingSlashes]), encoding: .utf8)! }
func json(_ x: [String: [String: String]]) -> String {
    let languages: [String] = x.keys.sorted().map { lang -> String in
        let entries = x[lang]!
        let lines: [String] = entries.keys.sorted().map { "  \(quoted($0)): \(quoted(entries[$0]!))" }
        return " \(quoted(lang)): {\n\(lines.joined(separator: ",\n"))\n }"
    }
    return "{\n\(languages.joined(separator: ",\n"))\n}\n"
}
func escape(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n") }
do {
    let data = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("i18n/strings.json"))) as! [String: Any]
    let langs = data["languages"] as! [String], keys = data["engineKeys"] as! [String], tr = data["strings"] as! [String: [String: String]]
    let order = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("scripts/i18n/order.json"))) as! [String]
    guard Set(order) == Set(tr.keys), order.count == tr.count else { throw NSError(domain: "Translation order does not match strings", code: 1) }
    let out = CommandLine.arguments.count > 1 ? URL(fileURLWithPath: CommandLine.arguments[1]) : root.appendingPathComponent("i18n")
    func value(_ k: String, _ l: String) -> String { let v = tr[k]![l] ?? ""; return v.isEmpty ? tr[k]!["en"]! : v }
    for lang in langs {
        let dir = out.appendingPathComponent("\(lang).lproj")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lines = ["/* Mugshot — auto-généré par make-i18n.swift */"] + order.map { "\"\($0)\" = \"\(escape(value($0, lang)))\";" }
        try (lines.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("Localizable.strings"), atomically: true, encoding: .utf8)
    }
    let engine = Dictionary(uniqueKeysWithValues: langs.map { l in (l, Dictionary(uniqueKeysWithValues: keys.map { ($0, value($0, l)) })) })
    try json(engine).write(to: out.appendingPathComponent("engine.json"), atomically: true, encoding: .utf8)
    print("\(tr.count) clés × \(langs.count) langues → \(out.path)")
    print("\(keys.count) clés moteur → \(out.appendingPathComponent("engine.json").path)")
} catch { fputs("\(error)\n", stderr); exit(1) }
