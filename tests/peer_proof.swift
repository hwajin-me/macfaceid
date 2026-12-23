import CryptoKit
import Foundation

@main struct PeerTests {
    static func main() throws {
        let a = Curve25519.Signing.PrivateKey(), b = Curve25519.Signing.PrivateKey()
        let nonce = PeerProof.challenge(), recipient = b.publicKey.rawRepresentation
        let p = try PeerProof.request(nonce, to: recipient, from: a)
        precondition(PeerProof.sender(of: p, nonce: nonce, recipient: recipient) == a.publicKey.rawRepresentation)
        precondition(PeerProof.sender(of: p, nonce: PeerProof.challenge(), recipient: recipient) == nil)
        precondition(PeerProof.name(p) == "Mac")
        precondition(p[108..<169].allSatisfy { $0 == 0 })
        let ok = try PeerProof.approval(p, by: b)
        precondition(PeerProof.valid(ok, packet: p, recipient: recipient))
        let admin = try PeerProof.request(nonce, to: recipient, from: a, purpose: .authorization)
        let adminOK = try PeerProof.approval(admin, by: b)
        precondition(PeerProof.valid(adminOK, packet: admin, recipient: recipient, purpose: .authorization))
        for purpose: PeerProof.Purpose in [.sudo, .unlock] {
            precondition(!PeerProof.valid(adminOK, packet: admin, recipient: recipient, purpose: purpose))
        }
        // A pairing approval proves the approver's key only; it never counts as an authentication.
        let pairing = try PeerProof.request(nonce, to: recipient, from: a, purpose: .pair)
        let pairingOK = try PeerProof.approval(pairing, by: b)
        precondition(PeerProof.purpose(of: pairing) == .pair)
        precondition(PeerProof.valid(pairingOK, packet: pairing, recipient: recipient, purpose: .pair))
        for purpose: PeerProof.Purpose in [.sudo, .unlock, .authorization] {
            precondition(!PeerProof.valid(pairingOK, packet: pairing, recipient: recipient, purpose: purpose))
        }
        precondition(!PeerProof.valid(ok, packet: p, recipient: recipient, purpose: .authorization))
        precondition(!PeerProof.valid(adminOK, packet: p, recipient: recipient))
        let other = try PeerProof.request(PeerProof.challenge(), to: recipient, from: a)
        precondition(!PeerProof.valid(ok, packet: other, recipient: recipient))
        let wrong = try PeerProof.approval(p, by: a)
        precondition(!PeerProof.valid(wrong, packet: p, recipient: recipient))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let unlock = try PeerProof.request(PeerProof.challenge(), to: recipient, from: a, purpose: .unlock, now: now)
        let approval = try PeerProof.approval(unlock, by: b)
        let device = a.publicKey.rawRepresentation
        precondition(PeerProof.valid(approval, packet: unlock, recipient: recipient, purpose: .unlock, deviceID: device, now: now))
        precondition(!PeerProof.valid(approval, packet: unlock, recipient: recipient, purpose: .sudo, now: now))
        precondition(!PeerProof.valid(ok, packet: p, recipient: recipient, purpose: .unlock))
        precondition(!PeerProof.valid(approval, packet: unlock, recipient: recipient, purpose: .unlock, deviceID: recipient, now: now))
        precondition(!PeerProof.valid(approval, packet: unlock, recipient: recipient, purpose: .unlock, now: now.addingTimeInterval(PeerProof.lifetime + PeerProof.clockSkew + 1)))
        // A few seconds of clock difference between the Macs is tolerated, more is not.
        precondition(PeerProof.valid(approval, packet: unlock, recipient: recipient, purpose: .unlock, deviceID: device, now: now.addingTimeInterval(31)))
        precondition(PeerProof.valid(approval, packet: unlock, recipient: recipient, purpose: .unlock, deviceID: device, now: now.addingTimeInterval(-3)))
        precondition(!PeerProof.valid(approval, packet: unlock, recipient: recipient, purpose: .unlock, now: now.addingTimeInterval(-(PeerProof.clockSkew + 1))))
        var corrupt = approval
        corrupt[0] ^= 1
        precondition(!PeerProof.valid(corrupt, packet: unlock, recipient: recipient, purpose: .unlock, now: now))
        var replay = PeerReplayCache()
        precondition(replay.consume(unlock, now: now))
        precondition(!replay.consume(unlock, now: now))
        precondition(!replay.consume(unlock, now: now.addingTimeInterval(31)))
        let ahead = try PeerProof.request(nonce, to: recipient, from: a, purpose: .unlock, now: now.addingTimeInterval(4))
        var skewReplay = PeerReplayCache()
        precondition(skewReplay.consume(ahead, now: now))
        precondition(!skewReplay.consume(ahead, now: now.addingTimeInterval(36)))
        let lan = LocalSubnet(address: LocalSubnet.ipv4("192.168.1.1")!, mask: 0xffffff00)
        precondition(lan.accepts(LocalSubnet.ipv4("192.168.1.100")!))
        for host in ["192.168.2.2", "192.168.1.1", "192.168.1.0", "192.168.1.255", "127.0.0.1", "8.8.8.8"] {
            precondition(!lan.accepts(LocalSubnet.ipv4(host)!))
        }
        let engineNonce = Data(repeating: 7, count: 32)
        let salt = Data(repeating: 9, count: 32)
        let requestRandom = engineNonce
        precondition(requestRandom == engineNonce)
        let bound = PeerProof.boundNonce(requestRandom, salt: salt)
        precondition(bound == Data(SHA256.hash(data: engineNonce + salt)))
        precondition(bound != PeerProof.boundNonce(Data(repeating: 8, count: 32), salt: salt))
        let boundPacket = try PeerProof.request(bound, to: recipient, from: a)
        precondition(PeerProof.sender(of: boundPacket, nonce: bound, recipient: recipient) != nil)
        precondition(PeerProof.sender(of: boundPacket, nonce: engineNonce, recipient: recipient) == nil)
        precondition(PeerProof.sender(of: boundPacket, nonce: Data(SHA256.hash(data: salt + engineNonce)), recipient: recipient) == nil)
        print("Peer signatures, challenge binding, local subnet checks OK")
    }
}
