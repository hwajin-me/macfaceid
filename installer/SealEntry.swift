import Foundation

/// Builds one user's enrollment-seal entry. Pure, so the rules can be tested without root.
enum SealEntry {
    enum Failure: Error, Equatable {
        case invalidPeerKey
        case peerKeyMissing
        case invalidCamera
        case invalidLimits
    }

    /// A base64 Ed25519 public key decodes to exactly 32 bytes.
    static func isValidPeerKey(_ key: String) -> Bool { Data(base64Encoded: key)?.count == 32 }

    /// - `peerKey`: nil keeps the sealed key, "" forgets it, otherwise a new key.
    /// - `camera`: nil keeps the sealed camera, "" forgets it, otherwise a device unique ID.
    /// - `limits`: nil keeps the sealed ones (as every automatic re-seal does).
    /// A peer requirement without a key would leave the engine unsealed, so it is refused.
    static func make(
        sha256: String, threshold: Double, liveness: Bool, peerRequired: Bool,
        peerKey: String?, camera: String?, backupCamera: String? = nil, limits: [String: Int]? = nil, previous: [String: Any], carryOver: Bool = false, now: Date = Date()
    ) throws -> [String: Any] {
        // Automatic re-seals (package update, `install`) read user-writable preferences: they may only
        // tighten an existing seal and keep its enrollment digest. Loosening goes through the app.
        var sha256 = sha256, threshold = threshold, liveness = liveness, peerRequired = peerRequired
        if carryOver, let sealed = previous["sha256"] as? String, !sealed.isEmpty {
            sha256 = sealed
            if let t = previous["minThreshold"] as? Double { threshold = max(threshold, t) }
            liveness = liveness || (previous["liveness"] as? Bool ?? true)  // the engine reads a missing key as on
            peerRequired = peerRequired || (previous["peerRequired"] as? Bool ?? false)
        }
        if let peerKey, !peerKey.isEmpty, !isValidPeerKey(peerKey) { throw Failure.invalidPeerKey }
        if let camera, camera.utf8.count > 512 || camera.contains(where: \.isNewline) {
            throw Failure.invalidCamera
        }
        let kept = (previous["peerKey"] as? String).flatMap { isValidPeerKey($0) ? $0 : nil }
        let sealedPeerKey = peerKey.map { $0.isEmpty ? nil : $0 } ?? kept
        guard !peerRequired || sealedPeerKey != nil else { throw Failure.peerKeyMissing }
        var entry: [String: Any] = [
            "sha256": sha256, "minThreshold": min(0.9, max(0.30, threshold)), "sealed": now,
            "liveness": liveness, "peerRequired": peerRequired,
        ]
        entry["peerKey"] = sealedPeerKey
        if let backupCamera, backupCamera.utf8.count > 512 || backupCamera.contains(where: \.isNewline) {
            throw Failure.invalidCamera
        }
        if let backupCamera {
            if !backupCamera.isEmpty { entry["backupCamera"] = backupCamera }
        } else if let kept = previous["backupCamera"] as? String {
            entry["backupCamera"] = kept
        }
        let keptCamera = (previous["camera"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let camera {
            if !camera.isEmpty { entry["camera"] = camera }
        } else {
            entry["camera"] = keptCamera
        }
        // Damaged sealed limits are not carried forward: the defaults apply again.
        if let limits, SealLimits(limits) == nil { throw Failure.invalidLimits }
        let keptLimits = previous[SealLimits.key].flatMap { SealLimits($0) }
        entry[SealLimits.key] = (carryOver ? nil : limits) ?? keptLimits?.dictionary
        return entry
    }
}
