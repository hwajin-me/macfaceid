import Darwin
import Foundation

struct Paths {
    /// The account's home from the user database, never `HOME`: a privileged check must
    /// not be pointed at another enrollment through the environment.
    /// Development and test binaries (anything outside a root-owned, write-protected
    /// bundle) may redirect it with `FACEID_TEST_HOME`, so tests never touch real data.
    static var userHome: URL {
        if let test = ProcessInfo.processInfo.environment["FACEID_TEST_HOME"], !test.isEmpty,
            !Paths(executable: Paths.currentExecutable, home: URL(fileURLWithPath: "/"))
                .isProtectedInstall()
        {
            return URL(fileURLWithPath: test, isDirectory: true)
        }
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else {
            return FileManager.default.homeDirectoryForCurrentUser
        }
        return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
    }
    static let currentExecutable: URL = {
        // The kernel's path of this image, not argv[0] or anything resolved later: whoever starts
        // the engine through a symbolic link could point it at the installed copy afterwards.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else {
            return URL(fileURLWithPath: "/nonexistent")
        }
        return URL(fileURLWithPath: String(cString: buffer))
    }()
    let executable: URL
    let home: URL
    init(
        executable: URL = Paths.currentExecutable,
        home: URL = Paths.userHome
    ) {
        self.executable = executable
        self.home = home
    }
    var contents: URL? {
        var p = executable.deletingLastPathComponent()
        while p.path != "/" {
            if p.lastPathComponent == "Contents" { return p }
            p.deleteLastPathComponent()
        }
        return nil
    }
    var resources: URL {
        contents?.appendingPathComponent("Resources") ?? executable.deletingLastPathComponent()
    }
    var modelsDirectory: URL { resources.appendingPathComponent("models") }
    var helpersDirectory: URL { resources.appendingPathComponent("helpers") }
    var i18nDirectory: URL { resources.appendingPathComponent("i18n") }
    var appDirectory: URL { home.appendingPathComponent("Library/Application Support/faceid") }
    var embeddings: URL { appDirectory.appendingPathComponent("embeddings.npy") }
    var socket: URL { appDirectory.appendingPathComponent("faceid.sock") }
    var logDirectory: URL { appDirectory.appendingPathComponent("logs") }
    var log: URL { logDirectory.appendingPathComponent("daemon.log") }
    func isProtectedInstall() -> Bool {
        guard let c = contents else { return false }
        let required = [
            c.deletingLastPathComponent(), c, resources, executable.deletingLastPathComponent(),
            executable, helpersDirectory, modelsDirectory, i18nDirectory,
        ]
        for path in required {
            var s = stat()
            guard lstat(path.path, &s) == 0, s.st_uid == 0, s.st_mode & 0o022 == 0,
                s.st_mode & S_IFMT != S_IFLNK
            else { return false }
        }
        for directory in [helpersDirectory, modelsDirectory, i18nDirectory] {
            var failed = false
            guard
                let entries = FileManager.default.enumerator(
                    at: directory, includingPropertiesForKeys: nil,
                    options: [],
                    errorHandler: { _, _ in
                        failed = true
                        return false
                    })
            else { return false }
            for case let entry as URL in entries {
                var info = stat()
                if lstat(entry.path, &info) != 0 || info.st_uid != 0 || info.st_mode & 0o022 != 0
                    || info.st_mode & S_IFMT == S_IFLNK
                {
                    return false
                }
            }
            if failed { return false }
        }
        return true
    }
}
