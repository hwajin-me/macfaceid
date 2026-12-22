import Foundation

/// `faceid face-data`: everything Settings › Face shows and manages, in one JSON answer.
/// Like `library`, it only touches files of the user who runs it. Adding learned looks changes the
/// enrollment: privileged checks refuse it until an administrator confirms the new seal.
enum FaceDataCommand {
    static let learnedGroup = "Learned"

    static func run(_ args: [String]) -> Int32 {
        do {
            switch args.first ?? "show" {
            case "show": break
            case "forget" where args.count == 2: try Robustness.forget(args[1], enrolled: vectors(Library.read()))
            case "add-learned": try addLearned()
            case "clear-history": try ScanHistory.clear()
            case "clear-images": try clearImages()
            case "erase": try erase()
            default: return 2
            }
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: summary(), options: [.sortedKeys]))
            return 0
        } catch {
            fputs("face-data: \(error)\n", stderr)
            return 1
        }
    }

    private static func vectors(_ rows: [[String: Any]]) -> [[Float]] {
        rows.compactMap { ($0["vector"] as? [NSNumber])?.map(\.floatValue) ?? $0["vector"] as? [Float] }
    }
    private static func originals(_ rows: [[String: Any]]) -> [[String: Any]] {
        rows.filter { $0["group"] as? String != learnedGroup }
    }
    private static func size(_ name: String) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: LogicStorage.path(name).path)[.size] as? NSNumber)?.intValue ?? 0
    }

    static func summary() throws -> [String: Any] {
        // Vectors and their descriptions are two files: never read between the two writes.
        let rows = try LogicStorage.locked("library.lock") { try Library.read() }, enrolled = vectors(rows)
        // How alike the enrolled looks are: a low value is a noisy enrollment, worth redoing.
        var mean = [Float](repeating: 0, count: 128)
        for v in enrolled { for i in mean.indices where i < v.count { mean[i] += v[i] } }
        let consistency = enrolled.map { Double(Cosine.similarity($0, mean)) }
        return [
            "vectors": enrolled.count,
            "enrollments": Set(originals(rows).compactMap { $0["group"] as? String }).count,
            "added": rows.count - originals(rows).count,
            "images": rows.filter { $0["face"] != nil }.count,
            "consistency": consistency.isEmpty ? 0 : consistency.reduce(0, +) / Double(consistency.count),
            "bytes": size("embeddings.npy") + size("samples.json"),
            "learned": Robustness.summary(enrolled),
            "promotable": Robustness.promotable(enrolled, original: vectors(originals(rows))).count,
            "history": ScanHistory.read(),
        ]
    }

    /// Added looks are capped at the newest 12; the enrolled faces stay as they are.
    static func addLearned() throws {
        try LogicStorage.locked("library.lock") {
            // Without the descriptions, looks added before would pass for enrolled faces.
            guard Library.describable else { throw CocoaError(.fileReadCorruptFile) }
            let rows = try Library.read(), base = originals(rows)
            let learned = Robustness.promotable(vectors(rows), original: vectors(base))
            guard !learned.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
            let earlier = rows.filter { $0["group"] as? String == learnedGroup }
            let added: [[String: Any]] = learned.map { ["id": UUID().uuidString.lowercased(), "group": learnedGroup, "vector": $0] }
            try Library.write(base + (earlier + added).suffix(12))
        }
    }
    static func clearImages() throws {
        try LogicStorage.locked("library.lock") {
            let kept = try Library.read().map { row in
                row.filter { !["face", "eyes", "aligned", "lighting", "motion", "light"].contains($0.key) }
            }
            // Same vectors: the seal and what was learned stay valid, only the images go.
            let meta = kept.map { row in
                var m = row
                m["hash"] = Library.key((row["vector"] as? [Float]) ?? [])
                m.removeValue(forKey: "vector")
                return m
            }
            try LogicStorage.atomic(JSONSerialization.data(withJSONObject: meta), to: LogicStorage.path("samples.json"))
        }
    }
    static func erase() throws {
        try ScanHistory.clear()
        try LogicStorage.locked("library.lock") { try Library.write([]) }
    }
}
