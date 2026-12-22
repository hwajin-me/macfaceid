import Foundation
import Security

/// The token's private key: Secure Enclave, in a keychain access group only Mugshot and its token
/// extension are entitled to.
///
/// The group is the protection. A key kept anywhere else (the token configuration is a plain
/// preferences file) can be used by any process of this user, without a face. The entitlement needs
/// a provisioning profile; without one every call here fails and no token is registered.
enum TokenKey {
    /// "<team>.us.myong.mugshot.token", read from our own signature: no team in the sources.
    private static let group: String? = {
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String]
        else { return nil }
        return groups.first { $0.hasSuffix(".us.myong.mugshot.token") }
    }()

    private static func query(_ tag: Data) -> [CFString: Any]? {
        guard let group else { return nil }
        return [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag, kSecAttrAccessGroup: group,
                kSecUseDataProtectionKeychain: true]
    }

    static func find(_ tag: Data) -> SecKey? {
        guard var query = query(tag) else { return nil }
        query[kSecReturnRef] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let result else { return nil }
        return (result as! SecKey)
    }

    static func make(_ tag: Data) -> SecKey? {
        guard let group, let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, nil) else { return nil }
        return SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecAttrTokenID: kSecAttrTokenIDSecureEnclave, kSecUseDataProtectionKeychain: true,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrApplicationTag: tag,
                                  kSecAttrAccessGroup: group, kSecAttrAccessControl: access] as [CFString: Any],
        ] as CFDictionary, nil)
    }

    static func delete(_ tag: Data) {
        if let query = query(tag) { SecItemDelete(query as CFDictionary) }
    }
}
