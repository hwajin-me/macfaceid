import Foundation
import CryptoKit
import Darwin
import Security

// Fixed-size signed messages. No passwords, user identifiers or camera data.
struct PeerProof {
    /// Requester random is the engine nonce, never an independently generated challenge.
    static func boundNonce(_ engineNonce: Data, salt: Data) -> Data {
        precondition(engineNonce.count == 32 && salt.count == 32)
        return Data(SHA256.hash(data: engineNonce + salt))
    }

    /// `pair` only proves the approver's key to Settings before it is sealed; the engine
    /// accepts 1–3 only, so a pairing approval can never stand in for an authentication.
    enum Purpose: UInt8 { case sudo = 1, unlock = 2, authorization = 3, pair = 4 }
    static let requestSize = 32 + 32 + 32 + 1 + 8 + 64 + 64
    static let responseSize = 64
    static let lifetime: TimeInterval = 30
    /// Tolerated clock difference between the two Macs (both are NTP-synced).
    static let clockSkew: TimeInterval = 5

    static func challenge() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        return Data(bytes)
    }

    static func request(_ nonce: Data, to recipient: Data, from key: Curve25519.Signing.PrivateKey, purpose: Purpose = .sudo, now: Date = Date()) throws -> Data {
        guard nonce.count == 32, recipient.count == 32 else { throw CocoaError(.coderInvalidValue) }
        var expiry = UInt64(now.timeIntervalSince1970 + lifetime).bigEndian
        // Preserve the v2 field width without transmitting the computer name.
        var label = Data("Mac".utf8)
        label.append(Data(repeating: 0, count: 64 - label.count))
        let expires: Data = withUnsafeBytes(of: &expiry) { Data($0) }
        var body = Data()
        for part in [nonce, recipient, key.publicKey.rawRepresentation, Data([purpose.rawValue]), expires, label] { body.append(part) }
        return body + (try key.signature(for: Data("Mugshot.request.v2".utf8) + body))
    }

    static func sender(of packet: Data, nonce: Data, recipient: Data, now: Date = Date()) -> Data? {
        guard packet.count == requestSize, nonce.count == 32, recipient.count == 32,
              packet.prefix(64) == nonce + recipient, fresh(packet, now: now), purpose(of: packet) != nil else { return nil }
        let sender = Data(packet.dropFirst(64).prefix(32))
        guard sender != recipient, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: sender),
              key.isValidSignature(packet.suffix(64), for: Data("Mugshot.request.v2".utf8) + packet.dropLast(64)) else { return nil }
        return sender
    }

    static func approval(_ packet: Data, by key: Curve25519.Signing.PrivateKey) throws -> Data {
        try key.signature(for: Data("Mugshot.approve.v2".utf8) + packet)
    }

    static func valid(_ approval: Data, packet: Data, recipient: Data, purpose: Purpose = .sudo, deviceID: Data? = nil, now: Date = Date()) -> Bool {
        guard approval.count == responseSize, packet.count == requestSize,
              Self.purpose(of: packet) == purpose, fresh(packet, now: now),
              deviceID == nil || Data(packet.dropFirst(64).prefix(32)) == deviceID,
              packet.dropFirst(32).prefix(32) == recipient,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: recipient) else { return false }
        return key.isValidSignature(approval, for: Data("Mugshot.approve.v2".utf8) + packet)
    }

    static func purpose(of packet: Data) -> Purpose? {
        guard packet.count == requestSize else { return nil }
        return Purpose(rawValue: packet[96])
    }

    static func fresh(_ packet: Data, now: Date = Date()) -> Bool {
        guard packet.count == requestSize else { return false }
        let expiry = packet[97..<105].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let remaining = Double(expiry) - now.timeIntervalSince1970
        return remaining > -clockSkew && remaining <= lifetime + clockSkew
    }

    static func name(_ packet: Data) -> String {
        String(decoding: packet[105..<169].prefix(while: { $0 != 0 }), as: UTF8.self)
            .filter { !$0.isNewline && $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) } }
    }

    static func code(_ packet: Data) -> String {
        SHA256.hash(data: packet).prefix(4).map { String(format: "%02X", $0) }.joined()
    }
}

struct LocalSubnet {
    let address: UInt32
    let mask: UInt32

    static func ipv4(_ text: String) -> UInt32? {
        var value = in_addr()
        guard inet_pton(AF_INET, text, &value) == 1 else { return nil }
        return UInt32(bigEndian: value.s_addr)
    }

    func accepts(_ peer: UInt32) -> Bool {
        func isPrivate(_ ip: UInt32) -> Bool {
            ip >> 24 == 10 || ip >> 20 == 0xac1 || ip >> 16 == 0xc0a8
        }
        let host = peer & ~mask
        return mask != 0 && isPrivate(address) && isPrivate(peer) && address != peer &&
            address & mask == peer & mask && host != 0 && host != ~mask
    }

    static func interfaces() -> [String: LocalSubnet] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [:] }
        defer { freeifaddrs(head) }
        var result = [String: LocalSubnet]()
        var next = first
        while let entry = next?.pointee {
            next = entry.ifa_next
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en"), entry.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let addr = entry.ifa_addr, addr.pointee.sa_family == AF_INET,
                  let mask = entry.ifa_netmask else { continue }
            func ip(_ ptr: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            let value = ip(addr)
            result[name] = LocalSubnet(address: value, mask: ip(mask))
        }
        return result
    }
}

// Main-actor owned in production. Keep consumed nonces for the entire validity window.
struct PeerReplayCache {
    private var used: [Data: Date] = [:]
    mutating func consume(_ packet: Data, now: Date = Date()) -> Bool {
        used = used.filter { $0.value > now }
        let nonce = Data(packet.prefix(32))
        guard PeerProof.fresh(packet, now: now), used[nonce] == nil else { return false }
        // Retain through expiry plus skew, including requests from a clock ahead of ours.
        let expiry = packet.dropFirst(97).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        used[nonce] = Date(timeIntervalSince1970: Double(expiry) + PeerProof.clockSkew)
        return true
    }
}
