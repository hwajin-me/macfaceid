// Pure PAM text transformations, ported from the former pam-install-root.sh and
// pam-uninstall-root.sh. No file access here, so tests can run them without root.
import Foundation

enum PAMConfig {
    static func isStagingFile(_ name: String) -> Bool {
        let prefix = ".mugshot-pam."
        guard name.hasPrefix(prefix) else { return false }
        let suffix = name.dropFirst(prefix.count)
        return suffix.count == 6 && suffix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    static let modulePath = "/usr/local/lib/pam/pam_faceid.so"
    static let sudoLine = "auth       sufficient     /usr/local/lib/pam/pam_faceid.so"
    static let lockLine = "auth       sufficient     /usr/local/lib/pam/pam_faceid.so lock"
    static let includeLine = "auth       include        sudo_local"
    static let disabledTouchIDMarker = "#faceid# "

    // MARK: line predicates

    private static func fields(_ line: String) -> [Substring] {
        line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
    }

    /// Any active rule (whatever its control or path) that loads a pam_faceid module.
    static func referencesFaceIDModule(_ line: String) -> Bool {
        let f = fields(line)
        guard f.count >= 3, !f[0].hasPrefix("#") else { return false }
        return (String(f[2]) as NSString).lastPathComponent == "pam_faceid.so"
    }

    static func containsFaceIDRule(_ text: String) -> Bool {
        lines(text).contains(where: referencesFaceIDModule)
    }

    static func isFaceIDRule(_ line: String) -> Bool {
        let f = fields(line)
        return f.count >= 3 && f[0] == "auth" && f[1] == "sufficient" && f[2] == Substring(modulePath)
    }

    private static func isRule(_ line: String, _ type: String, _ control: String, _ module: String) -> Bool {
        let f = fields(line)
        return f.count >= 3 && f[0] == Substring(type) && f[1] == Substring(control) && f[2] == Substring(module)
    }

    static func hasSudoLocalInclude(_ text: String) -> Bool {
        lines(text).contains { isRule($0, "auth", "include", "sudo_local") }
    }

    /// True when `current` is `backup` plus only the sudo_local include Mugshot added (blank
    /// lines and line endings aside): uninstall may then put the original bytes back.
    static func onlyAddedInclude(current: String, backup: String) -> Bool {
        guard hasSudoLocalInclude(current), !hasSudoLocalInclude(backup) else { return false }
        func meaningful(_ text: String) -> [String] {
            lines(text).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        return meaningful(current).filter { !isRule($0, "auth", "include", "sudo_local") } == meaningful(backup)
    }

    static func lines(_ text: String) -> [String] {
        var result = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if result.last == "" { result.removeLast() }
        return result
    }

    private static func join(_ lines: [String]) -> String {
        lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    private static func trimTrailingBlankLines(_ lines: [String]) -> [String] {
        var lines = lines
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines
    }

    // MARK: sudo_local

    // Keep this machine-wide opt-in with the managed rule across package upgrades.
    private static let reattachMarker = "# Mugshot: prefer pam_reattach"

    struct SudoOrder: Equatable {
        let installed: Bool
        let preferred: Bool
        let applied: Bool
    }

    // Never cross another PAM rule or import a module path from the client.
    private static func leadingReattach(_ rows: [String]) -> Int? {
        guard let index = rows.firstIndex(where: {
            guard let first = fields($0).first else { return false }
            return !first.hasPrefix("#")
        }) else { return nil }
        let f = fields(rows[index])
        guard f.count >= 3, f[0] == "auth", f[1] == "optional",
              f[2] == "pam_reattach.so" || (f[2].hasPrefix("/") && f[2].hasSuffix("/pam_reattach.so")),
              !rows[index].trimmingCharacters(in: .whitespaces).hasSuffix("\\") else { return nil }
        return index
    }

    static func sudoOrder(_ text: String) -> SudoOrder {
        let rows = lines(text)
        let preferred = rows.contains(reattachMarker)
        let active = rows.filter { row in
            guard let first = fields(row).first else { return false }
            return !first.hasPrefix("#")
        }
        let applied = leadingReattach(active) == 0 && active.count > 1 && isFaceIDRule(active[1])
        return SudoOrder(installed: active.contains(where: isFaceIDRule),
                         preferred: preferred || applied, applied: applied)
    }

    private static func otherRules(_ text: String) -> [String] {
        lines(text).filter { $0 != reattachMarker && !referencesFaceIDModule($0) }
    }

    static func installSudoLocal(_ existing: String?, preferReattach: Bool? = nil) -> String {
        let text = existing ?? ""
        var others = trimTrailingBlankLines(otherRules(text))
        let prefer = preferReattach ?? sudoOrder(text).preferred
        let position = prefer ? leadingReattach(others).map { $0 + 1 } ?? 0 : 0
        others.insert(contentsOf: prefer ? [reattachMarker, sudoLine] : [sudoLine], at: position)
        return join(others)
    }

    static func uninstallSudoLocal(_ existing: String) -> String {
        join(trimTrailingBlankLines(otherRules(existing)))
    }

    // MARK: Touch ID for sudo

    static let touchIDLine = "auth       sufficient     pam_tid.so"

    /// An active rule that loads Apple's module, with or without its path and version.
    static func hasTouchID(_ text: String) -> Bool {
        lines(text).contains { line in
            let f = fields(line)
            guard f.count >= 3, f[0] == "auth" else { return false }
            let name = (String(f[2]) as NSString).lastPathComponent
            return name == "pam_tid.so" || name.hasPrefix("pam_tid.so.")
        }
    }

    /// Adds Apple's rule right after Mugshot's, or last without one, and changes no other line. It
    /// stays when Mugshot is removed, like a rule the administrator wrote. Nil when it is there.
    static func addTouchID(_ existing: String?) -> String? {
        let text = existing ?? ""
        guard !hasTouchID(text) else { return nil }
        var rows = trimTrailingBlankLines(lines(text))
        var at = rows.lastIndex(where: referencesFaceIDModule).map { $0 + 1 } ?? rows.count
        // A rule may go on over several lines: never in the middle of one.
        while at > 0, rows[at - 1].hasSuffix("\\") {
            if at == rows.count { rows.append("") }
            at += 1
        }
        rows.insert(touchIDLine, at: at)
        return join(rows)
    }

    // MARK: /etc/pam.d/sudo

    /// Adds `auth include sudo_local` before the first auth rule when missing.
    /// Returns nil when the file already has it or the layout is unexpected.
    static func addSudoLocalInclude(_ sudo: String) -> String? {
        guard !hasSudoLocalInclude(sudo) else { return nil }
        var output: [String] = []
        var inserted = false
        for line in lines(sudo) {
            if !inserted, fields(line).first == "auth" {
                output.append(includeLine)
                inserted = true
            }
            output.append(line)
        }
        let text = join(output)
        guard inserted, text.contains("pam_opendirectory.so"), hasSudoLocalInclude(text) else { return nil }
        return text
    }

    /// Older versions commented out Touch ID with an exact marker. Restore only those
    /// lines; nil when there is nothing to restore or the result looks wrong.
    static func restoreTouchID(_ sudo: String, onlyTouchID: Bool) -> String? {
        var changed = false
        let output = lines(sudo).map { line -> String in
            guard line.hasPrefix(disabledTouchIDMarker) else { return line }
            let restored = String(line.dropFirst(disabledTouchIDMarker.count))
            if onlyTouchID && !isRule(restored, "auth", "sufficient", "pam_tid.so") { return line }
            changed = true
            return restored
        }
        let text = join(output)
        guard changed, text.contains("pam_opendirectory.so") else { return nil }
        return text
    }

    // MARK: screensaver

    private static func hasOpenDirectoryPolicy(_ lines: [String]) -> Bool {
        lines.contains { isRule($0, "auth", "required", "pam_opendirectory.so") }
            && lines.contains { isRule($0, "account", "required", "pam_opendirectory.so") }
    }

    /// Sufficient face rule just before OpenDirectory, so any failure falls through
    /// to the password. nil when the layout is unexpected (file left untouched).
    static func installScreensaverRule(_ screensaver: String) -> String? {
        var output: [String] = []
        var inserted = false
        for line in lines(screensaver) where !referencesFaceIDModule(line) {
            if !inserted, isRule(line, "auth", "required", "pam_opendirectory.so") {
                output.append(lockLine)
                inserted = true
            }
            output.append(line)
        }
        guard inserted, hasOpenDirectoryPolicy(output) else { return nil }
        return join(output)
    }

    /// nil when there is nothing of ours, or when removing it would leave an unexpected layout.
    static func uninstallScreensaverRule(_ screensaver: String) -> String? {
        let all = lines(screensaver)
        guard all.contains(where: referencesFaceIDModule) else { return nil }
        let output = all.filter { !referencesFaceIDModule($0) }
        guard hasOpenDirectoryPolicy(output) else { return nil }
        return join(output)
    }
}

/// Settings needs a byte comparison, not a full authorization and enrollment
/// inventory. Missing components require the CLI to inspect their installation rules.
enum ComponentFiles {
    static func current(resources: URL, module: String = PAMConfig.modulePath,
                        plugin: String = "/Library/Security/SecurityAgentPlugins/MugshotAuth.bundle") -> Bool? {
        let binary = "Contents/MacOS/MugshotAuth"
        let installed = URL(fileURLWithPath: plugin).appendingPathComponent(binary)
        let pairs = [(URL(fileURLWithPath: module), resources.appendingPathComponent("pam/pam_faceid.so")),
                     (installed, resources.appendingPathComponent("authorization/MugshotAuth.bundle/" + binary))]
        for (local, shipped) in pairs {
            var a = stat(), b = stat()
            guard lstat(local.path, &a) == 0, a.st_mode & S_IFMT == S_IFREG,
                  lstat(shipped.path, &b) == 0, b.st_mode & S_IFMT == S_IFREG else { return nil }
            if a.st_size != b.st_size { return false }
            guard let first = try? Data(contentsOf: local), let second = try? Data(contentsOf: shipped) else { return nil }
            if first != second { return false }
        }
        return true
    }
}
