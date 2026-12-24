import Foundation

/// The failed-scan count that MugshotHelper keeps, in a temporary folder and as this user.
@main struct FailureStoreTests {
    static func check(_ ok: Bool, _ message: String) {
        if !ok { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
    static func main() throws {
        let fm = FileManager.default, me = getuid()
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? fm.removeItem(at: folder) }
        var limits = SealLimits()
        (limits.failures, limits.pauseMinutes) = (3, 5)
        let path = FailureRecord.path(me, in: folder.path)
        func apply(_ event: FailureEvent, _ now: TimeInterval, scan: String = "a", token: String = UUID().uuidString) -> Bool {
            FailureStore.apply(event, scan: scan, token: token, uid: me, limits: limits, directory: folder.path, owner: me, now: now)
        }
        func state() -> FailureState { FailureRecord.read(path, owner: me) ?? FailureState() }

        for i in 0..<3 {
            check(!state().face.paused(1000), "not paused after \(i)")
            check(apply(.began, 1000) && state().open == "a" && apply(.faceFailed, 1000) && state().open == nil, "counted")
        }
        check(state().face.paused(1299) && !state().face.paused(1301), "paused for the sealed time")
        let mode = try fm.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        check(mode == 0o600, "closed to other accounts")
        check(try fm.contentsOfDirectory(atPath: folder.path) == ["failures-\(me).json"], "no temporary file left")
        check(apply(.faceMatched, 1400) && state().face == FailureLimit(), "a match clears")
        // Killed three times before the end of a scan.
        for i in 0..<4 { check(apply(.began, 2000, scan: "s\(i)"), "began") }
        check(state().face.paused(2001), "scans that never ended are failures")
        check(apply(.ended, 2001, scan: "s3") && state().open == nil && state().face.paused(2002), "an end does not lift the pause")
        // The end of one scan leaves another open, also when it was a match.
        check(apply(.faceMatched, 2500) && apply(.began, 2500, scan: "b") && apply(.ended, 2500) && apply(.faceMatched, 2500)
              && state().open == "b", "another scan stays open")
        check(apply(.began, 2500, scan: "b") && !state().face.doubtful, "the same start twice is one")
        check(apply(.ended, 2500, scan: "b") && apply(.faceMatched, 2500), "closed")
        for _ in 0..<5 { check(apply(.faceFailed, 2600, token: "same"), "sent again") }
        check(!state().face.doubtful && !state().face.paused(2601), "one event counts once")
        check(apply(.faceMatched, 2700), "cleared")
        // Shapes pause apart, longer each time.
        for _ in 0..<3 { check(apply(.shapeFailed, 3000), "shape") }
        check(state().shape.paused(3299) && !state().shape.paused(3301), "first shape pause")
        for _ in 0..<3 { check(apply(.shapeFailed, 4000), "shape") }
        check(state().shape.paused(4599), "the second lasts twice as long")
        check(apply(.shapeMatched, 5000) && state().shape == FailureLimit() && state().shapePauses == 0, "a shape clears shapes")

        // Files that are not the helper's.
        check(FailureRecord.read(path, owner: me + 1) == nil, "another owner")
        chmod(path, 0o622)
        check(FailureRecord.read(path, owner: me) == nil, "writable by others")
        try fm.removeItem(atPath: path)
        let elsewhere = folder.appendingPathComponent("elsewhere")
        try FailureRecord.encode(FailureState())!.write(to: elsewhere)
        try fm.createSymbolicLink(atPath: path, withDestinationPath: elsewhere.path)
        check(FailureRecord.read(path, owner: me) == nil, "a link is not read")
        let before = try Data(contentsOf: elsewhere)
        check(apply(.faceFailed, 6000), "a link is replaced")
        check(try Data(contentsOf: elsewhere) == before, "and not written through")
        check(FailureRecord.decode(try JSONEncoder().encode(FailureRecord(boot: "other", state: state()))) == nil, "another start of the Mac")
        check(FailureRecord.decode(Data(count: 5000)) == nil, "too long")
        chmod(folder.path, 0o777)
        check(!apply(.faceFailed, 6000), "a folder anyone can write is refused")
        chmod(folder.path, 0o755)
        check(!FailureStore.apply(.began, scan: "a", token: "t", uid: me, limits: limits, directory: folder.path + "/missing", owner: me), "no folder is made")

        // Only accounts with a sealed enrollment.
        let seal = folder.appendingPathComponent("seal.plist")
        try PropertyListSerialization.data(fromPropertyList: [String(me): [SealLimits.key: limits.dictionary]], format: .xml, options: 0).write(to: seal)
        check(FailureStore.limits(me, seal: seal, owner: me)?.failures == 3, "sealed limits")
        check(FailureStore.limits(me + 1, seal: seal, owner: me) == nil && FailureStore.limits(me, seal: seal, owner: me + 1) == nil, "no seal, no count")

        // What an engine sees when both files exist.
        var loose = FailureState(), strict = FailureState()
        for _ in 0..<3 { strict.apply(.faceFailed, scan: "a", now: 100, limits: limits) }
        loose.apply(.began, scan: "a", now: 100, limits: limits)
        check(loose.stricter(strict).face.paused(101) && loose.stricter(strict).open == "a", "the stricter of two")
        var wild = strict
        for _ in 0..<100 { wild.apply(.faceHovered, scan: "a", now: 100, limits: limits) }
        check(wild.restored(100).face.doubtful, "bounded")
        print("OK: failure store")
    }
}
