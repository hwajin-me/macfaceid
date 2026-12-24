import CryptoKit
import Darwin
import Foundation

enum LogicStorage {
    static var directory: URL = Config.appDirectory
    static func path(_ name: String) -> URL { directory.appendingPathComponent(name) }
    static func prepare() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    /// Files that a killed engine left before their rename.
    static func sweep(now: Date = Date()) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(".native-") {
            var info = stat()
            let path = directory.appendingPathComponent(name).path
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 3600 else { continue }
            unlink(path)
        }
    }
    static func atomic(_ data: Data, to url: URL) throws {
        try prepare()
        let temp = directory.appendingPathComponent(".native-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard rename(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    static func locked<T>(_ name: String, nonblocking: Bool = false, _ body: () throws -> T) throws -> T {
        try prepare()
        let fd = open(path(name).path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | (nonblocking ? LOCK_NB : 0)) == 0 else { throw CocoaError(.fileLocking) }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
    static func vectorBytes(_ rows: [[Float]]) -> Data {
        var data = Data()
        for v in rows.joined() {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }
    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum Robustness {
    private static let lock = NSRecursiveLock()
    private static var cacheStamp: String?
    private static var cache: [String: Any] = [:]
    static func identity(_ enrolled: [[Float]]) -> String {
        LogicStorage.hash(LogicStorage.vectorBytes(enrolled))
    }
    static func lightingBucket(_ brightness: Float) -> String {
        brightness < 60 ? "dark" : brightness > 180 ? "bright" : "normal"
    }
    static func occlusionReason(_ face: FaceRow) -> String? {
        let p = face.values
        guard p.count >= 15 else { return nil }
        if !p[4..<14].allSatisfy(\.isFinite) || hypot(p[10] - p[12], p[11] - p[13]) < p[2] * 0.08
            || (p[11] + p[13]) / 2 <= p[9]
        {
            return "possible-lower-face-occlusion"
        }
        return nil
    }
    /// One open, regular file only, never more than 128 KiB: a swapped, growing or special file
    /// cannot stall recognition or exceed the cap between the check and the read.
    static func boundedRead(_ path: String, limit: Int = 131072) -> (Data, stat)? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return nil }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 { if errno == EINTR { continue }; return nil }
            data.append(contentsOf: buffer.prefix(n))
            if data.count > limit { return nil }
        }
        return (data, info)
    }
    private static func read(_ enrolled: [[Float]]) -> [[String: Any]] {
        let url = LogicStorage.path("adaptive.json")
        guard let (data, info) = boundedRead(url.path) else { return [] }
        let stamp = "\(url.path)-\(info.st_mtimespec.tv_sec)-\(info.st_mtimespec.tv_nsec)-\(info.st_size)"
        if stamp != cacheStamp {
            cache = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            cacheStamp = stamp
        }
        guard cache["version"] as? Int == 1, cache["identity"] as? String == identity(enrolled),
            let rows = cache["templates"] as? [[String: Any]], rows.count <= 12,
            let size = enrolled.first?.count
        else { return [] }
        for row in rows {
            guard let v = row["vector"] as? [NSNumber], v.count == size,
                v.allSatisfy({ $0.floatValue.isFinite }), v.contains(where: { $0.floatValue != 0 }),
                let b = row["bucket"] as? String, ["dark", "normal", "bright"].contains(b)
            else { return [] }
        }
        return rows
    }
    /// How far below the best template the enrolled centroid may sit. One unusually close
    /// template (an outlier, a look-alike angle) cannot carry a match on its own.
    static let centroidSlack: Float = 0.12

    /// The best template score, capped near the score against the enrolled centroid.
    static func corroborated(_ v: [Float], enrolled: [[Float]]) -> Float {
        let best = Cosine.best(v, enrolled)
        guard enrolled.count >= 3, let dim = enrolled.first?.count, dim == v.count else { return best }
        var centroid = [Float](repeating: 0, count: dim)
        for row in enrolled where row.count == dim {
            let norm = sqrt(row.reduce(0) { $0 + $1 * $1 })
            guard norm > 0, norm.isFinite else { continue }
            for i in row.indices { centroid[i] += row[i] / norm }
        }
        return min(best, Cosine.similarity(v, centroid) + centroidSlack)
    }

    static func match(_ v: [Float], enrolled: [[Float]], bucket: String, adaptive: Bool) -> Float {
        let base = corroborated(v, enrolled: enrolled)
        guard adaptive else { return base }
        lock.lock()
        defer { lock.unlock() }
        let rows = read(enrolled)
        let preferred = rows.filter { $0["bucket"] as? String == bucket }
        // Require corroboration rather than trusting one unusually close learned sample. Looks that
        // proved themselves count for more; those that let someone else come close count no longer.
        let candidates = (preferred.isEmpty ? rows : preferred).filter { weight($0) >= 0.15 }.compactMap { row in
            (row["vector"] as? [NSNumber]).map { (score: Cosine.similarity(v, $0.map(\.floatValue)), weight: weight(row)) }
        }.sorted { $0.score > $1.score }
        guard candidates.count >= 2 else { return base }
        let (a, b) = (candidates[0], candidates[1])
        let aggregate = (a.score * a.weight + b.score * b.weight) / (a.weight + b.weight)
        return max(base, min(aggregate, base + 0.03))
    }
    /// How far a learned look is trusted, 0...1. Files from before this have none: in the middle.
    private static func weight(_ row: [String: Any]) -> Float {
        guard let w = (row["weight"] as? NSNumber)?.floatValue, w.isFinite else { return 0.5 }
        return min(max(w, 0), 1)
    }
    private static func unit(_ v: [Float]) -> [Float] {
        let norm = sqrt(v.reduce(0) { $0 + $1 * $1 })
        return norm > 0 ? v.map { $0 / norm } : v
    }
    /// Reinforcement after every accepted scan. The learned look that resembles this face gains
    /// weight and moves a little towards it; the others of the same light fade. A face unlike all of
    /// them becomes a new look in place of the least trusted. Always held close to the enrolled
    /// faces, so that many small steps cannot drift to someone else.
    static func learn(_ v: [Float], enrolled: [[Float]], bucket: String) {
        guard Config.adaptiveEnabled, ["dark", "normal", "bright"].contains(bucket), !enrolled.isEmpty,
            v.contains(where: { $0 != 0 }), v.allSatisfy(\.isFinite),
            enrolled.allSatisfy({
                $0.count == v.count && $0.allSatisfy(\.isFinite) && $0.contains(where: { $0 != 0 })
            })
        else { return }
        var centroid = [Float](repeating: 0, count: v.count)
        for row in enrolled {
            let norm = sqrt(row.reduce(0) { $0 + $1 * $1 })
            for i in row.indices { centroid[i] += row[i] / norm / Float(enrolled.count) }
        }
        let threshold = Config.cosineThreshold
        let margin = Float(Config.adaptiveMargin)
        guard Cosine.best(v, enrolled) >= threshold + margin, Cosine.similarity(v, centroid) >= 0.75,
            lock.try()
        else { return }
        defer { lock.unlock() }
        try? LogicStorage.locked("adaptive.lock", nonblocking: true) {
            var rows = read(enrolled)
            let same = rows.indices.filter { rows[$0]["bucket"] as? String == bucket }
            func vector(_ i: Int) -> [Float] { (rows[i]["vector"] as? [NSNumber])?.map(\.floatValue) ?? [] }
            let nearest = same.map { (index: $0, score: Cosine.similarity(v, vector($0))) }.max { $0.score < $1.score }
            let now = Date().timeIntervalSince1970.rounded()
            for i in same where i != nearest?.index { rows[i]["weight"] = weight(rows[i]) * 0.98 }
            if let nearest, nearest.score > 0.95 {
                let i = nearest.index, step: Float = 0.1
                let moved = zip(unit(vector(i)), unit(v)).map { $0 * (1 - step) + $1 * step }
                if Cosine.best(moved, enrolled) >= threshold + margin, Cosine.similarity(moved, centroid) >= 0.75 {
                    rows[i]["vector"] = moved
                }
                rows[i]["weight"] = weight(rows[i]) + 0.2 * (1 - weight(rows[i]))
                rows[i]["date"] = now
            } else {
                if same.count >= 4, let weakest = same.min(by: { weight(rows[$0]) < weight(rows[$1]) }) { rows.remove(at: weakest) }
                rows.append(["bucket": bucket, "vector": v, "date": now, "weight": Float(0.5)])
            }
            try store(rows, enrolled: enrolled)
        }
    }
    /// The opposite reward: a face that is clearly someone else came this close to a learned look.
    static func discourage(_ v: [Float], enrolled: [[Float]]) {
        guard Config.adaptiveEnabled, v.allSatisfy(\.isFinite), v.contains(where: { $0 != 0 }), lock.try() else { return }
        defer { lock.unlock() }
        try? LogicStorage.locked("adaptive.lock", nonblocking: true) {
            var rows = read(enrolled)
            var changed = false
            for i in rows.indices {
                guard let look = (rows[i]["vector"] as? [NSNumber])?.map(\.floatValue), look.count == v.count,
                      Cosine.similarity(v, look) >= Config.cosineThreshold else { continue }
                rows[i]["weight"] = weight(rows[i]) * 0.5
                changed = true
            }
            if changed { try store(rows.filter { weight($0) >= 0.1 }, enrolled: enrolled) }
        }
    }
    /// What was learned, for Settings › Face: never the vectors themselves.
    static func summary(_ enrolled: [[Float]]) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return read(enrolled).map { row in
            let vector = (row["vector"] as? [NSNumber])?.map(\.floatValue) ?? []
            var item: [String: Any] = ["id": Library.key(vector), "bucket": row["bucket"] ?? "normal",
                                       "score": Double(Cosine.best(vector, enrolled))]
            item["weight"] = Double(weight(row))
            if let date = row["date"] { item["date"] = date }
            return item
        }
    }
    /// Forgets one learned look.
    static func forget(_ id: String, enrolled: [[Float]]) throws {
        lock.lock()
        defer { lock.unlock() }
        try LogicStorage.locked("adaptive.lock") {
            let rows = read(enrolled).filter { row in
                Library.key((row["vector"] as? [NSNumber])?.map(\.floatValue) ?? []) != id
            }
            try store(rows, enrolled: enrolled)
        }
    }
    private static func store(_ rows: [[String: Any]], enrolled: [[Float]]) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "version": 1, "identity": identity(enrolled), "templates": Array(rows.suffix(12)),
        ])
        try LogicStorage.atomic(data, to: LogicStorage.path("adaptive.json"))
        cacheStamp = nil
    }
    static func reset() throws {
        lock.lock()
        defer { lock.unlock() }
        try LogicStorage.locked("adaptive.lock") {
            let url = LogicStorage.path("adaptive.json")
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            cacheStamp = nil
            cache = [:]
        }
    }
}
