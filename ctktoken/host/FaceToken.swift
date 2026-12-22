import CryptoKit
import CryptoTokenKit
import Foundation
import Security

/// The app's side of the token extension (ctktoken/): makes the Secure Enclave key and its
/// self-signed certificate, and registers or removes the one token. Only the app that contains the
/// extension can do this. Registering changes no account: macOS uses the identity for
/// authentication only once it is paired with a user (installer/TokenPairing.swift, as root).
enum FaceToken {
    static let classID = "us.myong.mugshot.tokenhost.token"
    private static let keyID = "key"
    private static let keyTag = Data("us.myong.mugshot.token.key".utf8)

    enum Failure: Error { case unavailable, certificate }

    private static var driver: TKTokenDriver.Configuration? { TKTokenDriver.Configuration.driverConfigurations[classID] }
    static var isAvailable: Bool { driver != nil }
    static var isRegistered: Bool { driver?.tokenConfigurations.isEmpty == false }

    /// A new key every time: an old certificate can never be used again after a re-registration.
    /// Returns the public key hash, macOS's name for the identity when it is paired.
    static func register() throws -> String {
        guard let driver else { throw Failure.unavailable }
        remove()
        guard let key = TokenKey.make(keyTag), let point = SecKeyCopyPublicKey(key)
            .flatMap({ SecKeyCopyExternalRepresentation($0, nil) as Data? }) else { throw Failure.unavailable }
        var registered = false
        defer { if !registered { TokenKey.delete(keyTag) } }
        let der = try TokenCertificate.selfSigned(publicKey: P256.Signing.PublicKey(x963Representation: point),
                                                  name: "Mugshot Face ID") {
            guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, $0 as CFData, nil)
            else { throw Failure.certificate }
            return signature as Data
        }
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let certificateItem = TKTokenKeychainCertificate(certificate: certificate, objectID: "certificate"),
              let keyItem = TKTokenKeychainKey(certificate: certificate, objectID: keyID) else { throw Failure.certificate }
        certificateItem.label = "Mugshot Face ID"
        keyItem.label = "Mugshot Face ID"
        keyItem.canSign = true
        keyItem.canDecrypt = false
        keyItem.canPerformKeyExchange = false
        keyItem.isSuitableForLogin = true
        // Asked at every signature; what the field takes is decided in the extension.
        keyItem.constraints = [NSNumber(value: TKTokenOperation.signData.rawValue): "PIN"]
        // A new name too: macOS keeps the certificates it has seen under a token's name, and
        // would go on looking for the old identity.
        let configuration = driver.addTokenConfiguration(for: UUID().uuidString)
        configuration.configurationData = keyTag   // names the key; the key itself never leaves the keychain
        configuration.keychainItems = [certificateItem, keyItem]
        registered = true
        return Insecure.SHA1.hash(data: point).map { String(format: "%02X", $0) }.joined()
    }

    static func remove() {
        if let driver { for id in driver.tokenConfigurations.keys { driver.removeTokenConfiguration(for: id) } }
        TokenKey.delete(keyTag)
    }
}

/// Just enough DER for one self-signed P-256 certificate (client authentication only).
enum TokenCertificate {
    static func selfSigned(publicKey: P256.Signing.PublicKey, name: String, now: Date = Date(),
                           sign: (Data) throws -> Data) throws -> Data {
        let ecdsaSHA256 = sequence(oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        let subject = sequence(tag(0x31, sequence(oid([0x55, 0x04, 0x03]), tag(0x0C, Data(name.utf8)))))
        var serial = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        serial[0] = serial[0] & 0x7F | 0x40   // positive, no leading zero
        func critical(_ id: [UInt8], _ value: Data) -> Data { sequence(oid(id), Data([0x01, 0x01, 0xFF]), tag(0x04, value)) }
        let extensions = sequence(
            critical([0x55, 0x1D, 0x13], sequence()),                                  // not a CA
            critical([0x55, 0x1D, 0x0F], tag(0x03, Data([0x07, 0x80]))),               // digitalSignature
            sequence(oid([0x55, 0x1D, 0x25]), tag(0x04, sequence(oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02])))))
        let body = sequence(
            tag(0xA0, tag(0x02, Data([2]))), tag(0x02, serial), ecdsaSHA256, subject,
            sequence(time(now.addingTimeInterval(-3600)), time(now.addingTimeInterval(10 * 365 * 86400))),
            subject, publicKey.derRepresentation, tag(0xA3, extensions))
        return sequence(body, ecdsaSHA256, tag(0x03, Data([0]) + (try sign(body))))
    }

    private static func tag(_ tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 { length.append(UInt8(content.count)) } else {
            var n = content.count, bytes: [UInt8] = []
            while n > 0 { bytes.insert(UInt8(n & 0xFF), at: 0); n >>= 8 }
            length.append(0x80 | UInt8(bytes.count)); length.append(contentsOf: bytes)
        }
        return Data([tag]) + length + content
    }
    private static func sequence(_ parts: Data...) -> Data { tag(0x30, parts.reduce(Data(), +)) }
    private static func oid(_ bytes: [UInt8]) -> Data { tag(0x06, Data(bytes)) }
    private static func time(_ date: Date) -> Data {   // UTCTime until 2049, then GeneralizedTime
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        let late = Calendar(identifier: .gregorian).component(.year, from: date) >= 2050
        f.dateFormat = late ? "yyyyMMddHHmmss'Z'" : "yyMMddHHmmss'Z'"
        return tag(late ? 0x18 : 0x17, Data(f.string(from: date).utf8))
    }
}
