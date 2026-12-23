import Foundation
import Security

func L(_ key: String) -> String { key }

@main
struct KeychainReadinessTest {
    static func main() {
        // Keep the test independent of the login keychain's lock state.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("fixture.keychain").path
        let password = UUID().uuidString
        var fixture: SecKeychain?
        let status = password.withCString {
            SecKeychainCreate(path, UInt32(password.utf8.count), $0, false, nil, &fixture)
        }
        precondition(status == errSecSuccess)
        guard let fixture else { fatalError("Fixture keychain missing") }
        defer { SecKeychainDelete(fixture) }
        let query: [String: Any] = [
            kSecMatchSearchList as String: [fixture],
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "us.myong.mugshot.test." + UUID().uuidString,
            kSecAttrAccount as String: "fixture",
        ]
        precondition(!LoginPasswordStore.hasReadablePassword(in: query))
        var add = query
        add.removeValue(forKey: kSecMatchSearchList as String)
        add[kSecUseKeychain as String] = fixture
        add[kSecValueData as String] = Data("test-fixture-only".utf8)
        precondition(SecItemAdd(add as CFDictionary, nil) == errSecSuccess)
        defer { SecItemDelete(query as CFDictionary) }
        precondition(LoginPasswordStore.hasReadablePassword(in: query),
                     "Noninteractive read must work for a readable legacy item")
        print("OK: readiness checks real readable data without authentication UI")
    }
}
