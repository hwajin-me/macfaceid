import Foundation

struct RecognitionRules: Codable, Equatable {
    var enabled = true
    var wifi = false
    var ssid = ""
    var location = false
    var latitude: Double?
    var longitude: Double?
    var radius = 200.0
    var phone = false
    var address = ""

    // Optional collections preserve decoding of the original single-condition document.
    // An explicitly empty collection must never fall back to a removed legacy condition.
    var ssids: [String]?
    var locations: [RecognitionLocation]?
    var addresses: [String]?
    var macIDs: [UUID]?

    var networks: [String] {
        get { ssids ?? (ssid.isEmpty ? [] : [ssid]) }
        set { ssids = newValue }
    }
    var places: [RecognitionLocation] {
        get {
            if let locations { return locations }
            guard let latitude, let longitude else { return [] }
            return [RecognitionLocation(name: "Location", latitude: latitude,
                                        longitude: longitude, radius: radius)]
        }
        set { locations = newValue }
    }
    var phones: [String] {
        get { addresses ?? (address.isEmpty ? [] : [address]) }
        set { addresses = newValue }
    }

    /// Alternatives within each condition are OR; enabled condition types remain AND.
    func denial(network: String?, distances: [UUID: Double], signals: [String: Int], macID: UUID? = nil) -> String? {
        guard enabled else { return "cond.off" }
        if let macIDs, !macIDs.contains(where: { $0 == macID }) { return "cond.mac.waiting" }
        if wifi && !networks.contains(where: { !$0.isEmpty && $0 == network }) {
            return "cond.wifi.waiting"
        }
        if location && !places.contains(where: { place in
            guard place.isValid, let distance = distances[place.id], distance.isFinite else { return false }
            return distance >= 0 && distance <= place.radius
        }) { return "cond.location.outside" }
        if phone && !phones.contains(where: { address in
            guard !address.isEmpty, let signal = signals[address] else { return false }
            return (-65 ... -1).contains(signal)
        }) { return "cond.phone.waiting" }
        return nil
    }

    /// Why recognition is paused, as a localization key (`cond.*`), or nil when allowed.
    func denial(network: String?, distance: Double?, signal: Int?) -> String? {
        guard enabled else { return "cond.off" }
        if wifi && (ssid.isEmpty || network != ssid) { return "cond.wifi.waiting" }
        if location {
            guard radius.isFinite, radius >= 0, let distance, distance.isFinite,
                  distance >= 0, distance <= radius else { return "cond.location.outside" }
        }
        if phone {
            guard !address.isEmpty, let signal, (-65 ... -1).contains(signal) else { return "cond.phone.waiting" }
        }
        return nil
    }
}

struct RecognitionLocation: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var radius = 200.0

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite && radius.isFinite &&
        (-90...90).contains(latitude) && (-180...180).contains(longitude) && radius >= 0
    }
}

struct RecognitionProfile: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var rules: RecognitionRules
    var savedSettings: Data?
    var automatic: Bool?
}

/// Local to one Mac; deliberately excluded from PortablePreferences.
struct RecognitionProfiles: Codable, Equatable {
    var version = 1
    var profiles: [RecognitionProfile]
    var selectedID: UUID?
    var automaticSelection: Bool?

    var candidates: [RecognitionProfile] {
        profiles.filter { profile in
            let rules = profile.rules
            return profile.automatic == true && rules.enabled &&
                (rules.wifi || rules.location || rules.phone || rules.macIDs != nil)
        }
    }

    func matchingProfile(network: String?, distances: (RecognitionRules) -> [UUID: Double], signals: [String: Int], macID: UUID) -> UUID? {
        let matches = candidates.filter {
            $0.rules.denial(network: network, distances: distances($0.rules), signals: signals, macID: macID) == nil
        }
        return matches.count == 1 ? matches[0].id : nil
    }

    init(migrating rules: RecognitionRules = RecognitionRules()) {
        // Materialize legacy coordinates once so their identity is stable.
        var migrated = rules
        migrated.networks = rules.networks
        migrated.places = rules.places
        migrated.phones = rules.phones
        let profile = RecognitionProfile(name: "Default", rules: migrated)
        profiles = [profile]
        selectedID = profile.id
    }

    var isValid: Bool {
        version == 1 && Set(profiles.map(\.id)).count == profiles.count &&
        (selectedID == nil || profiles.contains { $0.id == selectedID }) &&
        profiles.allSatisfy { profile in
            let ids = profile.rules.places.map(\.id)
            let macs = profile.rules.macIDs ?? []
            return Set(ids).count == ids.count && Set(macs).count == macs.count
        }
    }

    var activeIndex: Int? { profiles.firstIndex { $0.id == selectedID } }
}

// Only portable preferences. Never replicate credentials, biometrics, local grants or device identifiers.
struct PortablePreferences: Codable, Equatable {
    let hud: Bool
    let modal: Bool
    let scanOnHover: Bool
    let scanOnLockInput: Bool
}
