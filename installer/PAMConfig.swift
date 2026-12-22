// Pure PAM text transformations, ported from the former pam-install-root.sh and
// pam-uninstall-root.sh. No file access here, so tests can run them without root.
import Foundation

enum PAMConfig {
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

    /// Our rule first, followed by every existing line that is not ours.
    static func installSudoLocal(_ existing: String?) -> String {
        let others = trimTrailingBlankLines(lines(existing ?? "").filter { !referencesFaceIDModule($0) })
        return join([sudoLine] + others)
    }

    static func uninstallSudoLocal(_ existing: String) -> String {
        join(trimTrailingBlankLines(lines(existing).filter { !referencesFaceIDModule($0) }))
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
