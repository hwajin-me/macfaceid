import CryptoKit
import Foundation

// Stand-ins for the app. No real iCloud, keychain or preferences.
func L(_ key: String) -> String { key }
final class Settings { static let shared = Settings(); var historyDays = 30 }
final class RecognitionEnvironment { static let shared = RecognitionEnvironment(); let macID = UUID() }
enum Paths {
    static let supportDir = "/nonexistent", root = "/nonexistent", bundled = true
    static let childEnv = [String: String]()
}
enum Run { static func faceidCmd(_ arguments: [String]) -> (String, [String]) { ("/usr/bin/false", arguments) } }

@main struct HistorySyncTests {
    static func check(_ ok: Bool, _ message: String) {
        if !ok { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let local = base.appendingPathComponent("local"), root = base.appendingPathComponent("cloud/History")
        try fm.createDirectory(at: local.appendingPathComponent("photos"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let a = UUID(), b = UUID(), ids = (0..<3).map { _ in UUID().uuidString }, now = Date().timeIntervalSince1970
        // As the engine writes it, with an older row that has no id.
        let rows: [[String: Any]] = ids.map { ["id": $0, "date": now - 60, "kind": "sudo", "outcome": "ok", "seconds": 0.5, "score": 0.7] }
            + [["date": now - 120, "kind": "lock", "outcome": "mismatch", "seconds": 1.0]]
        try JSONSerialization.data(withJSONObject: rows).write(to: local.appendingPathComponent("history.json"))
        for id in ids { try Data("picture \(id)".utf8).write(to: local.appendingPathComponent("photos/\(Int(now))-\(id).jpg")) }
        try Data().write(to: local.appendingPathComponent("photos/notes.txt"))
        let scans = LocalHistory.scans(in: local, days: 30), photos = LocalHistory.photos(in: local)
        check(scans.count == 4 && photos.count == 3 && scans[3].id == nil, "local history is read")

        let words = "correct horse battery"
        let key = try HistoryCloud.key(words, mac: a), other = try HistoryCloud.key(words, mac: b)
        check(key != other, "each Mac has its own key")
        check((try? HistoryCloud.key("short", mac: a)) == nil, "short passphrase")
        var index = HistoryIndex(name: "Desk", days: 30, scans: scans)
        let source = HistorySource.remote(a)
        check(source.includes(a) && !source.includes(b) && !source.includes(nil), "only the selected Mac")
        check(HistorySource.local.includes(nil) && !HistorySource.local.includes(a), "local history filter")
        check(HistorySource.local.available(in: [:]) == .local, "local filter survives a refresh")
        check(source.available(in: [a: .ready(index)]) == source, "keep an available Mac")
        check(source.available(in: [b: .ready(index)]) == .all, "removed Mac no longer in picker")
        for copy in [HistoryCloud.Copy.locked, .downloading, .outdated] {
            check(source.available(in: [a: copy]) == .all, "unavailable Mac no longer in picker")
        }
        func publish(_ pictures: [String: URL], write: Bool = true, batch: Int = 40) throws -> Bool {
            try HistoryCloud.publish(index, photos: pictures, root: root, mac: a, key: key, writeIndex: write, batch: batch).more
        }
        let folder = root.appendingPathComponent(a.uuidString)
        func names() throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath: folder.path)) }
        check(try publish(photos, batch: 2), "more to come")
        check(try !publish(photos, batch: 2) && names().count == 4, "index and three pictures")
        var advances = 0
        func advance() -> Int { advances += 1; return index.sequence }
        _ = try HistoryCloud.publish(index, photos: photos, root: root, mac: a, key: key,
                                     writeIndex: false, nextSequence: advance)
        check(advances == 0, "unchanged poll must not advance the stored sequence")
        try fm.removeItem(at: folder.appendingPathComponent("index.encrypted"))
        _ = try HistoryCloud.publish(index, photos: photos, root: root, mac: a, key: key,
                                     writeIndex: false, nextSequence: advance)
        check(advances == 1, "restoring a missing index needs a fresh sequence")
        for name in try names() {
            let text = String(decoding: try Data(contentsOf: folder.appendingPathComponent(name)), as: UTF8.self)
            check(!text.contains("picture") && !text.contains("Desk") && !text.contains("sudo"), "nothing readable in iCloud")
        }
        // The other Mac.
        let keys: (UUID) throws -> SymmetricKey = { try HistoryCloud.key(words, mac: $0) }
        guard case .ready(let seen)? = HistoryCloud.others(root: root, mac: b, key: keys)[a] else { fatalError("read on the other Mac") }
        check(seen == index, "the same scans")
        check(HistoryCloud.photo(ids[0], root: root, mac: a, key: key) == Data("picture \(ids[0])".utf8), "the picture")
        check(HistoryCloud.others(root: root, mac: a, key: keys).isEmpty, "not its own")
        check(HistoryCloud.others(root: root, mac: b) { try HistoryCloud.key("another passphrase", mac: $0) }[a] == .locked, "other passphrase")
        guard case .ready(let late)? = HistoryCloud.others(root: root, mac: b, now: Date().addingTimeInterval(31 * 86400), key: keys)[a]
        else { fatalError("late") }
        check(late.scans.isEmpty, "expired scans of a Mac that stays off")
        // Hostile files: swapped pictures, another Mac's folder, links, traversal.
        let first = folder.appendingPathComponent(ids[0] + ".photo"), second = folder.appendingPathComponent(ids[1] + ".photo")
        let kept = try Data(contentsOf: first)
        try Data(contentsOf: second).write(to: first)
        check(HistoryCloud.photo(ids[0], root: root, mac: a, key: key) == nil, "a swapped picture is refused")
        try kept.write(to: first)
        check(HistoryCloud.photo("../" + ids[0], root: root, mac: a, key: key) == nil, "an id is an id")
        let copied = UUID()
        try fm.copyItem(at: folder, to: root.appendingPathComponent(copied.uuidString))
        check(HistoryCloud.others(root: root, mac: b, key: keys)[copied] == .locked, "a folder copied to another Mac's name")
        try fm.removeItem(at: root.appendingPathComponent(copied.uuidString))
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let linked = UUID()
        try fm.createSymbolicLink(at: root.appendingPathComponent(linked.uuidString), withDestinationURL: outside)
        try check((try? HistoryCloud.publish(index, photos: [:], root: root, mac: linked, key: key, writeIndex: true)) == nil
            && fm.contentsOfDirectory(atPath: outside.path).isEmpty, "a link is not written through")
        try HistoryCloud.remove(root: root, mac: linked)
        check(fm.fileExists(atPath: outside.path), "nor deleted through")
        // Expired or removed here: gone there. What is not ours stays.
        try Data("x".utf8).write(to: folder.appendingPathComponent("keep.txt"))
        index.scans.removeFirst()
        _ = try publish(photos)
        check(try !names().contains(ids[0] + ".photo") && names().contains("keep.txt"), "a deleted scan takes its picture along")
        _ = try publish([:], write: false)
        check(try names() == ["index.encrypted", "keep.txt"], "pictures off")
        try fm.removeItem(at: folder.appendingPathComponent("index.encrypted"))
        _ = try publish([:], write: false)
        check(try names().contains("index.encrypted"), "written again when missing")
        try HistoryCloud.remove(root: root, mac: a)
        check(!fm.fileExists(atPath: folder.path), "all copies removed")
        // Put back, crowded out, unreadable.
        index.sequence = 5
        let first5 = try HistoryCloud.publish(index, photos: [:], root: root, mac: a, key: key, writeIndex: true)
        check(HistoryCloud.intact(root: root, mac: a, digest: first5.digest), "own index")
        let old = try Data(contentsOf: folder.appendingPathComponent("index.encrypted"))
        index.sequence = 6
        let sixth = try HistoryCloud.publish(index, photos: [:], root: root, mac: a, key: key, writeIndex: true)
        try old.write(to: folder.appendingPathComponent("index.encrypted"))
        check(!HistoryCloud.intact(root: root, mac: a, digest: sixth.digest), "the owner sees an old index")
        check(HistoryCloud.others(root: root, mac: b, seen: [a: 6], key: keys)[a] == .outdated, "so does a reader")
        for _ in 0..<40 {
            let junk = root.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: junk, withIntermediateDirectories: true)
            try Data(count: 64).write(to: junk.appendingPathComponent("index.encrypted"))
        }
        var derived = 0
        let crowded = HistoryCloud.others(root: root, mac: b, seen: [a: 5]) { derived += 1; return $0 == a ? key : other }
        guard case .ready? = crowded[a] else { fatalError("a known Mac comes first") }
        check(derived == HistoryCloud.macLimit, "a bounded number of keys")
        check(HistoryCloud.others(root: root, mac: b, active: { false }, key: keys).isEmpty, "stops when turned off")
        let gone = photos.mapValues { _ in base.appendingPathComponent("nothing") }
        check(try !publish(gone, batch: 1), "unreadable pictures are not tried again at once")
        check(LocalHistory.scans(in: local, days: 1, now: Date().addingTimeInterval(2 * 86400)).isEmpty, "expired scans are not shared")
        // A picture that cannot be deleted is not "up to date".
        _ = try HistoryCloud.publish(index, photos: photos, root: root, mac: a, key: key, writeIndex: true)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        check((try? HistoryCloud.publish(index, photos: [:], root: root, mac: a, key: key, writeIndex: false)) == nil, "pictures left are an error")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        _ = try HistoryCloud.publish(index, photos: [:], root: root, mac: a, key: key, writeIndex: false)
        check(try !fm.contentsOfDirectory(atPath: folder.path).contains { $0.hasSuffix(".photo") }, "and go the next time")
        print("OK: history sync")
    }
}
