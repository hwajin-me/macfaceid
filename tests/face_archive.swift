import Foundation

enum Run {
    static func faceidCmd(_ sub: [String]) -> (String, [String]) {
        (CommandLine.arguments[1], sub)
    }
}
enum Paths {
    static let bundled = true
    static let root = ""
    // The engine ignores HOME; dev/test builds honour FACEID_TEST_HOME instead.
    static let childEnv = ["HOME": CommandLine.arguments[2], "FACEID_TEST_HOME": CommandLine.arguments[2]]
}

@main
struct ArchiveTest {
    static func main() throws {
        let password = UUID().uuidString
        let sample = FaceSample(id: "a", group: "a", vector: (0..<128).map { Float($0)/3 },
                                face: Data(repeating: 123, count: 100000), light: 95, sector: 3, sceneLight: 140)
        precondition(sample.directionLabel == "↘")
        let second = FaceSample(id: "b", group: "b", vector: (0..<128).map { Float(128-$0)/4 },
                                face: Data(repeating: 47, count: 25000), light: 186, sector: 8, sceneLight: 90)
        struct Copy: Codable, Identifiable, Equatable {
            let id: String
            let saved: Date
            let samples: [FaceSample]
        }
        let initial = Date(timeIntervalSince1970: 1700000000)
        let first = Copy(id: "mac1/home", saved: initial, samples: [sample])
        let work = Copy(id: "mac1/work", saved: initial, samples: [second])
        let peer = Copy(id: "mac2/home", saved: initial, samples: [second, sample])
        let combined = Copy(id: first.id, saved: initial.addingTimeInterval(1), samples: [sample, second])
        let merged = try FaceCloud.replacing([first, work, peer], with: combined, expectedDate: initial, saved: \.saved)
        let encrypted = try FaceCloud.encrypt(merged, password: password, profile: true)
        let decoded: [Copy] = try FaceCloud.decrypt(encrypted, password: password, profile: true)
        precondition(decoded == [combined, work, peer])
        for conflict in [decoded, [work, peer], [first, first]] {
            precondition((try? FaceCloud.replacing(conflict, with: combined, expectedDate: initial, saved: \.saved)) == nil)
        }
        precondition((try? FaceCloud.validate([sample, sample])) == nil)
        var zero = [Float](repeating: 0, count: 128)
        precondition((try? FaceCloud.validate([FaceSample(id: "zero", group: "x", vector: zero)])) == nil)
        zero[0] = .nan
        precondition((try? FaceCloud.validate([FaceSample(id: "nan", group: "x", vector: zero)])) == nil)
        print("PASS two faces, three profile slots, conflict and malformed vector checks")
        let ciphertext = try FaceCloud.seal([sample, second], password: password)
        let restored = try FaceCloud.unseal(ciphertext, password: password)
        precondition(restored == [sample, second])
        let profile = try FaceCloud.encrypt([sample, second], password: password, profile: true)
        let roundTrip: [FaceSample] = try FaceCloud.decrypt(profile, password: password, profile: true)
        precondition(roundTrip == restored)
        precondition((try? FaceCloud.unseal(profile, password: password)) == nil)
        let invalid: [FaceSample]? = try? FaceCloud.decrypt(ciphertext, password: password, profile: true)
        precondition(invalid == nil)
        var altered = ciphertext
        altered[20] ^= 1
        precondition((try? FaceCloud.unseal(altered, password: password)) == nil)
        precondition((try? FaceCloud.unseal(ciphertext, password: "a wrong passphrase")) == nil)
        var local = try FaceArchive.local()
        precondition(local.samples.isEmpty)
        local.samples = restored
        var saved = try FaceArchive.local(replacing: local)
        precondition(saved.samples == restored)
        saved.samples[0].clearImages()
        saved = try FaceArchive.local(replacing: saved)
        precondition(saved.samples[0].face == nil && saved.samples[0].sector == nil)
        precondition(saved.samples[0].sceneLight == nil && saved.samples[0].light == nil)
        precondition(saved.samples[0].vector == sample.vector)
        precondition(saved.samples[1] == second)
        saved.samples = []
        let cleared = try FaceArchive.local(replacing: saved)
        precondition(cleared.samples.isEmpty)
        print("OK: encrypted roundtrip, corruption, wrong password, private archive CRUD")
    }
}
