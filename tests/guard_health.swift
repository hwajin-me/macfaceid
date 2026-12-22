import Foundation

// Decisions of the safety guard (installer/Guard.swift): it unhooks only what would block the
// native password or Touch ID, and leaves a healthy install alone.
@main struct GuardHealthTests {
    static func check(_ value: Bool, _ message: String) {
        if !value {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }
    static func main() {
        typealias H = Guard.Health
        let healthy = H(pamHooked: true, moduleValid: true, rightsWrapped: true, pluginValid: true, appPresent: true)
        check(!healthy.anything, "healthy install is left alone")

        var h = healthy
        h.moduleValid = false
        check(h.pamBroken && !h.authorizationBroken && h.anything, "missing or foreign PAM module unhooks sudo only")

        h = healthy
        h.pluginValid = false
        check(h.authorizationBroken && !h.pamBroken && h.anything, "invalid plugin restores the rights only")

        h = healthy
        h.appPresent = false
        check(h.anything && !h.pamBroken && !h.authorizationBroken, "deleted app unhooks everything")

        let nothing = H(pamHooked: false, moduleValid: false, rightsWrapped: false, pluginValid: false, appPresent: false)
        check(!nothing.anything, "nothing hooked: nothing to do even without app or components")

        h = nothing
        h.rightsWrapped = true
        h.appPresent = true
        check(h.authorizationBroken, "rights wrapped with no plugin at all")

        // Unprivileged runs never act.
        let paths = InstallerPaths(resources: URL(fileURLWithPath: NSTemporaryDirectory()))
        if !SystemInstaller.isRoot { check(Guard.run(paths, settle: 0) == 77, "guard refuses to run unprivileged") }
        print("guard health decisions: all passed")
    }
}
