import Foundation

@main struct TokenIdentityTests {
    static func main() {
        let hash = String(repeating: "0A", count: 20), value = ";tokenidentity;" + hash
        precondition(TokenIdentity.value(hash + "\n") == value)
        for bad in ["", "0A", hash + "0", hash.lowercased(), String(hash.dropLast()) + ";", String(hash.dropLast()) + "é"] {
            precondition(TokenIdentity.value(bad) == nil, bad)
        }
        let record = [";ShadowHash;HASHLIST:<x>", ";SecureToken;", ";tokenidentity;" + String(repeating: "BB", count: 20), value]
        precondition(TokenIdentity.ours(recorded: [value, ";ShadowHash;HASHLIST:<x>"], record: record) == [value],
                     "only what we added, and never the password")
        precondition(TokenIdentity.ours(recorded: [value], record: Array(record.dropLast())).isEmpty)
        print("token identity: ok")
    }
}
