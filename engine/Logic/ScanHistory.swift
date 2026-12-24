import Foundation

/// The outcome of one scan, kept for Settings › Face: what asked, when, how it ended. Never a face
/// vector; a picture only in `PhotoLog`, under the same `id`.
struct ScanRecord {
    var id = UUID().uuidString
    let verb: String
    let dialog: String?
    let ok: Bool
    let reason: String
    let seconds: TimeInterval

    /// `test`, `lock`, `sudo`, `admin`, `token`, or the kind of dialog.
    var kind: String {
        switch verb {
        case "DIAGNOSE": return "test"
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
        for word in ["cancelled", "spoof", "mismatch", "lighting", "attention", "turn", "camera", "peer"] where reason.hasPrefix(word) {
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
    static let limit = 5000, sizeLimit = 2 * 1024 * 1024
    static var retention: TimeInterval { TimeInterval(Config.historyDays) * 86400 }
    private static let cacheLock = NSLock()
    private static var cached: (data: Data, rows: [[String: Any]])?
    static var url: URL { LogicStorage.path("history.json") }

    static func add(_ record: ScanRecord, at date: Date = Date()) {
        guard Config.historyEnabled else { return }
        var row: [String: Any] = ["id": record.id, "date": date.timeIntervalSince1970.rounded(), "kind": record.kind,
                                  "outcome": record.outcome, "seconds": (record.seconds * 100).rounded() / 100]
        if record.verb == "DIAGNOSE", let mode = record.dialog { row["diagnostic"] = mode }
        if let score = record.score, score >= 0 { row["score"] = (score * 1000).rounded() / 1000 }
        if record.reason.contains("head-turn") { row["turn"] = true }
        if record.ok && record.reason == "finger-shape" { row["shape"] = true }
        try? LogicStorage.locked("history.lock") {
            try store(retained((load() ?? []) + [row], now: date))
        }
    }
    private static func store(_ rows: [[String: Any]]) throws {
        let data = try JSONSerialization.data(withJSONObject: rows)
        try LogicStorage.atomic(data, to: url)
        cacheLock.withLock { cached = (data, rows) }
    }

    private static func load() -> [[String: Any]]? {
        // The settings CLI can clear history while the daemon is running.
        guard let (data, _) = Robustness.boundedRead(url.path, limit: sizeLimit) else {
            cacheLock.withLock { cached = nil }
            return nil
        }
        return cacheLock.withLock {
            if let cached, cached.data == data { return cached.rows }
            guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
            cached = (data, rows)
            return rows
        }
    }

    private static func retained(_ rows: [[String: Any]], now: Date) -> [[String: Any]] {
        let cutoff = now.timeIntervalSince1970 - retention
        return Array(rows.filter { ($0["date"] as? Double ?? 0) >= cutoff }.suffix(limit))
    }

    static func containsLocked(_ id: String) -> Bool {
        (load() ?? []).contains { $0["id"] as? String == id }
    }

    static func read() -> [[String: Any]] {
        retained(load() ?? [], now: Date())
    }

    static func prune(now: Date = Date()) throws {
        try LogicStorage.locked("history.lock") {
            LogicStorage.sweep(now: now)
            guard let rows = load() else { return PhotoLog.pruneLocked(now: now) }
            let recent = retained(rows, now: now)
            PhotoLog.pruneLocked(now: now, ids: Set(recent.compactMap { $0["id"] as? String }))
            if recent.count != rows.count { try store(recent) }
        }
    }

    /// One scan and its picture.
    static func remove(_ id: String) throws {
        try LogicStorage.locked("history.lock") {
            try PhotoLog.removeLocked(id: id)
            try store((load() ?? []).filter { $0["id"] as? String != id })
        }
    }

    static func clear() throws {
        try LogicStorage.locked("history.lock") {
            try PhotoLog.removeLocked()
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            cacheLock.withLock { cached = nil }
        }
    }
}
