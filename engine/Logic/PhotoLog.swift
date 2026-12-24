import Foundation

/// The picture of each authentication that succeeded, when asked for in Settings. Around the face
/// only, in this user's folder, and gone with the scan history.
enum PhotoLog {
    static let formats = ["heic", "jpg", "webp"]
    /// Whatever the days say: pictures never take more than this.
    static let budget = 500 * 1024 * 1024
    static var directory: URL { LogicStorage.path("photos") }

    /// `<seconds>-<scan id>.<format>`
    static func parse(_ name: String) -> (date: Double, id: String)? {
        let parts = name.split(separator: ".")
        guard parts.count == 2, formats.contains(String(parts[1])), let dash = parts[0].firstIndex(of: "-"),
              let date = UInt32(parts[0][..<dash]), let id = UUID(uuidString: String(parts[0][parts[0].index(after: dash)...]))
        else { return nil }
        return (Double(date), id.uuidString)
    }

    /// Two and a half faces wide: enough to see who and where, not the whole room.
    static func portrait(_ image: BGRImage, face: CGRect, side: Int) -> BGRImage {
        guard face.width.isFinite, face.height.isFinite, face.midX.isFinite, face.midY.isFinite else { return image }
        let size = min(Double(max(face.width, face.height)) * 2.5, Double(min(image.width, image.height)))
        let x = min(max(0, Double(face.midX) - size / 2), Double(image.width) - size)
        let y = min(max(0, Double(face.midY) - size / 2), Double(image.height) - size)
        let crop = LogicImage.crop(image, x: Int(x), y: Int(y), width: Int(size), height: Int(size))
        return crop.width > side ? LogicImage.resize(crop, width: side, height: side) : crop
    }
    static func encode(_ image: BGRImage, format: String) -> (data: Data, format: String)? {
        switch format {
        case "webp": if let data = WebP.encode(image) { return (data, "webp") }
        case "heic": if let data = try? LogicImage.encode(image, type: "public.heic", quality: 0.7) { return (data, "heic") }
        default: break
        }
        return (try? LogicImage.jpeg(image, quality: 0.8)).map { ($0, "jpg") }
    }

    /// After its scan is in the history, and only while it still is: removed meanwhile, no picture stays behind.
    static func add(_ image: BGRImage, face: CGRect, id: String, at date: Date = Date(),
                    format: String = Config.photoFormat) {
        guard UUID(uuidString: id) != nil else { return }
        // Lossless takes several times the space: a smaller picture.
        guard let photo = encode(portrait(image, face: face, side: format == "webp" ? 320 : 480), format: format) else { return }
        try? LogicStorage.locked("history.lock") {
            guard ScanHistory.containsLocked(id) else { return }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let name = "\(Int(date.timeIntervalSince1970))-\(id).\(photo.format)"
            try LogicStorage.atomic(photo.data, to: directory.appendingPathComponent(name))
            pruneLocked(now: date)
        }
    }
    private static func files() -> [(url: URL, date: Double, id: String, size: Int)] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .compactMap { url in
                parse(url.lastPathComponent).map {
                    (url, $0.date, $0.id, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }.sorted { $0.date > $1.date }
    }
    /// Under `history.lock`.
    /// `ids`: the scans still in the history; a picture without one cannot be seen or deleted any more.
    static func pruneLocked(now: Date, ids: Set<String>? = nil) {
        let cutoff = now.timeIntervalSince1970 - ScanHistory.retention
        var total = 0
        for file in files() {
            total += file.size
            if file.date < cutoff || total > budget || ids?.contains(file.id) == false { try? FileManager.default.removeItem(at: file.url) }
        }
    }
    static func removeLocked(id: String? = nil) throws {
        for file in files() where id == nil || file.id == id { try FileManager.default.removeItem(at: file.url) }
    }
}
