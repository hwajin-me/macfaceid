import Foundation

final class Log {
    static let shared = Log()
    private let lock = NSLock()
    private let path: URL
    private let formatter: DateFormatter
    init(path: URL = Config.paths.log) {
        self.path = path
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        self.formatter = formatter
        // The app reads our output through a pipe. If it ever stops reading, lines are dropped:
        // a full pipe must not block a scan (or every later one, behind this lock).
        var info = stat()
        if fstat(STDOUT_FILENO, &info) == 0, info.st_mode & S_IFMT == S_IFIFO {
            _ = fcntl(STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) | O_NONBLOCK)
        }
    }
    func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        let line = "[faceid] " + message
        // The throwing form: the other raises an exception (a crash) once the app's end is closed.
        try? FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
        do {
            try FileManager.default.createDirectory(
                at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = try FileManager.default.attributesOfItem(atPath: path.path)[.size] as? NSNumber,
                size.intValue > 2 * 1024 * 1024
            {
                let backup = URL(fileURLWithPath: path.path + ".1")
                if FileManager.default.fileExists(atPath: backup.path) {
                    try FileManager.default.removeItem(at: backup)
                }
                try FileManager.default.moveItem(at: path, to: backup)
            }
        } catch {}
        let data = Data((formatter.string(from: Date()) + " " + line + "\n").utf8)
        if !FileManager.default.fileExists(atPath: path.path) {
            FileManager.default.createFile(atPath: path.path, contents: nil)
        }
        if let h = try? FileHandle(forWritingTo: path) {
            defer { try? h.close() }
            do {
                try h.seekToEnd()
                try h.write(contentsOf: data)
            } catch {}
        }
    }
    static func log(_ message: String) { shared.write(message) }
}
