import Foundation

/// The outcome of one scan, kept for Settings › Face: what asked, when, how it ended. Never an
/// image or a face vector.
struct ScanRecord {
    let verb: String
    let dialog: String?
    let ok: Bool
    let reason: String
    let seconds: TimeInterval

    /// `verify`, `lock`, `sudo`, `authorization`, `token`, or the kind of dialog.
    var kind: String {
        switch verb {
        case "VERIFY_LOCK": return "lock"
        case "VERIFY_SUDO": return "sudo"
        case "VERIFY_AUTHZ": return "admin"
        case "VERIFY_TOKEN": return "token"
        case "VERIFY_DIALOG": return dialog ?? "admin"
        default: return "test"
        }
    }
    /// One word the app translates; `other` when nothing fits.
    var outcome: String {
        if ok { return "ok" }
        for word in ["cancelled", "spoof", "mismatch", "lighting", "attention", "camera", "peer"] where reason.hasPrefix(word) {
            return word
        }
        if reason.contains("unclear-face") { return "crowd" }
        return reason.contains("no-face") ? "noface" : "other"
    }
    var score: Double? {
        for key in ["score=", "best="] {
            guard let range = reason.range(of: key) else { continue }
            return Double(reason[range.upperBound...].prefix { $0.isNumber || $0 == "." || $0 == "-" })
        }
        return nil
    }
}

enum ScanHistory {
    static let limit = 50
    static var url: URL { LogicStorage.path("history.json") }

    static func add(_ record: ScanRecord, at date: Date = Date()) {
        guard Config.historyEnabled else { return }
        var row: [String: Any] = ["date": date.timeIntervalSince1970.rounded(), "kind": record.kind,
                                  "outcome": record.outcome, "seconds": (record.seconds * 100).rounded() / 100]
        if let score = record.score, score >= 0 { row["score"] = (score * 1000).rounded() / 1000 }
        if record.reason.contains("head-turn") { row["turn"] = true }
        try? LogicStorage.locked("history.lock") {
            let rows = Array((read() + [row]).suffix(limit))
            try LogicStorage.atomic(JSONSerialization.data(withJSONObject: rows), to: url)
        }
    }
    static func read() -> [[String: Any]] {
        guard let (data, _) = Robustness.boundedRead(url.path) else { return [] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    }
    static func clear() throws {
        try LogicStorage.locked("history.lock") {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}
