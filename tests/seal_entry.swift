import Foundation

// Seal-entry rules the root installer applies (installer/SealEntry.swift). No root, no files.
@main struct SealEntryTests {
    static func check(_ value: @autoclosure () throws -> Bool, _ message: String) {
        if (try? value()) != true {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }
    static func failure(_ body: () throws -> Any) -> SealEntry.Failure? {
        do {
            _ = try body()
            return nil
        } catch let error as SealEntry.Failure { return error } catch { return nil }
    }
    static func main() throws {
        let key = Data(repeating: 7, count: 32).base64EncodedString()
        let other = Data(repeating: 9, count: 32).base64EncodedString()
        func make(
            required: Bool = false, peerKey: String? = nil, camera: String? = nil, backupCamera: String? = nil,
            previous: [String: Any] = [:], threshold: Double = 0.42
        ) throws -> [String: Any] {
            try SealEntry.make(
                sha256: "ab", threshold: threshold, liveness: true, peerRequired: required,
                peerKey: peerKey, camera: camera, backupCamera: backupCamera, previous: previous)
        }
        check(failure { try make(required: true) } == .peerKeyMissing, "required without key refused")
        check(
            failure { try make(required: true, peerKey: "", previous: ["peerKey": key]) } == .peerKeyMissing,
            "forgetting the key while required is refused")
        check(failure { try make(peerKey: "c2hvcnQ=") } == .invalidPeerKey, "short key refused")
        check(failure { try make(peerKey: "not base64!") } == .invalidPeerKey, "garbage key refused")
        check(failure { try make(camera: "a\nb") } == .invalidCamera, "camera with newline refused")

        var entry = try make(required: true, peerKey: key)
        check(entry["peerKey"] as? String == key && entry["peerRequired"] as? Bool == true, "new key sealed")
        entry = try make(required: true, previous: ["peerKey": key])
        check(entry["peerKey"] as? String == key, "nil keeps the sealed key")
        entry = try make(peerKey: other, previous: ["peerKey": key])
        check(entry["peerKey"] as? String == other, "new key replaces the old one")
        entry = try make(peerKey: "", previous: ["peerKey": key])
        check(entry["peerKey"] == nil, "empty key forgets it")
        entry = try make(required: false, previous: ["peerKey": "corrupt"])
        check(entry["peerKey"] == nil, "an invalid stored key is not carried forward")
        check(
            failure { try make(required: true, previous: ["peerKey": "corrupt"]) } == .peerKeyMissing,
            "an invalid stored key cannot satisfy a requirement")

        entry = try make(camera: "cam-1")
        check(entry["camera"] as? String == "cam-1", "camera sealed")
        entry = try make(previous: ["camera": "cam-1"])
        check(entry["camera"] as? String == "cam-1", "nil keeps the camera")
        entry = try make(camera: "", previous: ["camera": "cam-1"])
        check(entry["camera"] == nil, "empty camera forgets it")

        entry = try make(camera: "cam-1", backupCamera: "cam-2")
        check(entry["backupCamera"] as? String == "cam-2", "backup camera sealed")
        check((try make(previous: entry))["backupCamera"] as? String == "cam-2", "nil keeps backup")
        check((try make(backupCamera: "", previous: entry))["backupCamera"] == nil, "empty clears backup")
        check(failure { try make(backupCamera: "a\nb") } == .invalidCamera, "malformed backup refused")
        check((try make(threshold: 0.1))["minThreshold"] as? Double == 0.30, "threshold floor")
        check((try make(threshold: 2))["minThreshold"] as? Double == 0.9, "threshold ceiling")
        let plain = try make()
        check(plain["liveness"] as? Bool == true && plain["sha256"] as? String == "ab", "fields")
        let sealed: [String: Any] = ["sha256": "old", "minThreshold": 0.6, "liveness": true, "peerRequired": true, "peerKey": key]
        let auto = try SealEntry.make(sha256: "new", threshold: 0.3, liveness: false, peerRequired: false,
            peerKey: nil, camera: nil, previous: sealed, carryOver: true)
        check(auto["sha256"] as? String == "old" && auto["minThreshold"] as? Double == 0.6
            && auto["liveness"] as? Bool == true && auto["peerRequired"] as? Bool == true,
            "automatic re-seal only tightens and keeps the digest")
        let tighter = try SealEntry.make(sha256: "new", threshold: 0.8, liveness: true, peerRequired: true,
            peerKey: nil, camera: nil, previous: sealed, carryOver: true)
        check(tighter["minThreshold"] as? Double == 0.8, "automatic re-seal may tighten")
        let explicit = try SealEntry.make(sha256: "new", threshold: 0.3, liveness: false, peerRequired: false,
            peerKey: nil, camera: nil, previous: sealed)
        check(explicit["sha256"] as? String == "new" && explicit["liveness"] as? Bool == false, "explicit seal may loosen")
        var strict = SealLimits()
        strict.tokenLiveness = true; strict.failures = 3
        func limits(_ value: [String: Int]?, previous: [String: Any], carryOver: Bool = false) throws -> SealLimits? {
            let e = try SealEntry.make(sha256: "a", threshold: 0.4, liveness: true, peerRequired: false, peerKey: nil,
                camera: nil, limits: value, previous: previous, carryOver: carryOver)
            return SealLimits(e[SealLimits.key])
        }
        let limited: [String: Any] = ["sha256": "old", "limits": strict.dictionary]
        check(try limits(strict.dictionary, previous: [:]) == strict, "limits sealed")
        // Entries added later keep their default in an older seal, and are read strictly.
        let older = ["tokenLiveness": 0, "tokenIdle": 10, "failures": 5, "pauseMinutes": 2]
        check(SealLimits(older) == SealLimits(), "an older seal has the defaults")
        check(SealLimits(older.merging(["stepUp": 2]) { $1 }) == nil, "a malformed flag is refused")
        check(SealLimits(older.merging(["stepUp": 0, "attention": 0, "adminTurn": 1]) { $1 })?.attention == false, "flags are read")
        check(try limits(nil, previous: limited) == strict, "nil keeps the sealed limits")
        check(try limits(SealLimits().dictionary, previous: limited, carryOver: true) == strict, "automatic re-seal keeps the limits")
        check(try limits(nil, previous: ["limits": ["failures": 999]]) == SealLimits(), "damaged limits fall back to the defaults")
        check(failure { try limits(["failures": 1], previous: [:]) as Any } == .invalidLimits, "incomplete limits refused")
        print("seal entry rules: all passed")
    }
}
