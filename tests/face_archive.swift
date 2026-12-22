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
                                face: Data(repeating: 123, count: 100000))
        let ciphertext = try FaceCloud.seal([sample], password: password)
        let restored = try FaceCloud.unseal(ciphertext, password: password)
        precondition(restored == [sample])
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
        precondition(saved.samples[0].face == nil)
        saved.samples = []
        let cleared = try FaceArchive.local(replacing: saved)
        precondition(cleared.samples.isEmpty)
        print("OK: encrypted roundtrip, corruption, wrong password, private archive CRUD")
    }
}
