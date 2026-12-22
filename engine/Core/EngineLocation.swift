import Darwin
import Foundation
import Security

/// Where the running engine must live, checked by whoever is about to believe its answer (the same
/// rule as pam/engine_peer.h). A signature alone also fits an engine taken from an older release,
/// started from anywhere, that does not know the newer sealed limits.
enum EngineLocation {
    static let app = "/Applications/Mugshot.app"
    static let parts = ["Contents", "Resources", "faceid", "faceid"]

    static func installed(_ code: SecCode) -> Bool {
        var staticCode: SecStaticCode?
        var url: CFURL?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyPath(staticCode, [], &url) == errSecSuccess, let url else { return false }
        return installed((url as URL).path)
    }
    /// Exactly the installed engine; every step owned by root, writable by nobody else, and on the
    /// volume of /Applications (an image mounted there could claim any owner).
    static func installed(_ path: String, app: String = app, owner: uid_t = 0) -> Bool {
        guard path == ([app] + parts).joined(separator: "/") else { return false }
        var parent = stat()
        guard lstat((app as NSString).deletingLastPathComponent, &parent) == 0 else { return false }
        var step = app
        for next in [""] + parts {
            if !next.isEmpty { step += "/" + next }
            var info = stat()
            guard lstat(step, &info) == 0, info.st_uid == owner, info.st_mode & 0o022 == 0,
                  info.st_mode & S_IFMT != S_IFLNK, info.st_dev == parent.st_dev else { return false }
        }
        return true
    }
}
