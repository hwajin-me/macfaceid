import CryptoKit
import Foundation
import Security

// The token's certificate is hand-made DER: Security must accept it and its own signature. And with
// no entitlement (this program has none) no key may be made anywhere else.
@main struct FaceTokenTests {
    static func main() throws {
        let key = P256.Signing.PrivateKey()
        for now in [Date(), Date(timeIntervalSince1970: 2_400_000_000)] {   // validity ends in 2036, and after 2050
            let der = try TokenCertificate.selfSigned(publicKey: key.publicKey, name: "Mugshot Face ID", now: now) {
                try key.signature(for: $0).derRepresentation
            }
            let certificate = SecCertificateCreateWithData(nil, der as CFData)!
            precondition(SecCertificateCopySubjectSummary(certificate)! as String == "Mugshot Face ID")
            let point = SecKeyCopyExternalRepresentation(SecCertificateCopyKey(certificate)!, nil)! as Data
            precondition(point == key.publicKey.x963Representation, "the certificate names another key")
            var trust: SecTrust?
            precondition(SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
            SecTrustSetAnchorCertificates(trust!, [certificate] as CFArray)
            SecTrustSetVerifyDate(trust!, now as CFDate)
            var error: CFError?
            precondition(SecTrustEvaluateWithError(trust!, &error), "\(String(describing: error))")
        }
        precondition(TokenKey.make(Data("test".utf8)) == nil && TokenKey.find(Data("test".utf8)) == nil)
        precondition(!FaceToken.isRegistered)
        print("face token: ok")
    }
}
