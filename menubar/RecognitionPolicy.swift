import Foundation
import CoreLocation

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
    private static let legacyPlace = UUID(uuidString: "6D756773-686F-4000-8000-000000000001")!
    var places: [RecognitionLocation] {
        get {
            if let locations { return locations }
            guard let latitude, let longitude else { return [] }
            // The same one each time: distances are matched to places by it.
            return [RecognitionLocation(id: Self.legacyPlace, name: "Location", latitude: latitude,
                                        longitude: longitude, radius: radius)]
        }
        set { locations = newValue }
    }
    var phones: [String] {
        get { addresses ?? (address.isEmpty ? [] : [address]) }
        set { addresses = newValue }
    }

    enum Scenario: String, CaseIterable, Identifiable {
        case match = "prefs.match", mac = "prefs.noMac", wifi = "prefs.noWifi"
        case location = "prefs.noLocation", phone = "prefs.noPhone"
        var id: String { rawValue }
    }

    var previewScenarios: [Scenario] {
        Scenario.allCases.filter {
            switch $0 {
            case .match: return true
            case .mac: return macIDs != nil
            case .wifi: return wifi
            case .location: return location
            case .phone: return phone
            }
        }
    }

    // One synthetic environment shared by all candidates. Use one network and
    // one physical position, never a separate successful reading per profile.
    struct Sample {
        let network: String?
        let position: RecognitionLocation?
        let signals: [String: Int]
        let mac: UUID?

        func distances(_ rules: RecognitionRules) -> [UUID: Double] {
            guard rules.location, let position else { return [:] }
            let fix = CLLocation(latitude: position.latitude, longitude: position.longitude)
            var result: [UUID: Double] = [:]
            for place in rules.places where place.isValid {
                result[place.id] = fix.distance(from: CLLocation(latitude: place.latitude, longitude: place.longitude))
            }
            return result
        }

        func denial(_ rules: RecognitionRules) -> String? {
            var stable = rules
            stable.locations = rules.places // materialize legacy coordinates once
            return stable.denial(network: network, distances: distances(stable), signals: signals, macID: mac)
        }
    }

    func sample(_ scenario: Scenario, on mac: UUID) -> Sample {
        var signals: [String: Int] = [:]
        if phone && scenario != .phone {
            for address in phones where !address.isEmpty { signals[address] = -50 }
        }
        return Sample(network: wifi && scenario != .wifi ? networks.first { !$0.isEmpty } : nil,
                      position: location && scenario != .location ? places.first(where: \.isValid) : nil,
                      signals: signals, mac: scenario == .mac ? nil : mac)
    }

    func preview(_ scenario: Scenario, on mac: UUID) -> String? {
        sample(scenario, on: mac).denial(self)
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

/// Two evaluations can choose the same profile before the main queue drains.
/// A callback may consume only its own evaluation, even when the target is unchanged.
struct ProfileSwitchQueue {
    private var pending: UUID?

    mutating func schedule() -> UUID {
        let ticket = UUID()
        pending = ticket
        return ticket
    }

    mutating func cancel() { pending = nil }

    mutating func consume(_ ticket: UUID) -> Bool {
        guard pending == ticket else { return false }
        pending = nil
        return true
    }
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

    enum Selection: Equatable {
        case noCandidates, noMatch, ambiguous, unavailable(UUID), selected(UUID)
    }

    // Check all matches before looking at presets. A missing preset must never
    // turn two matching profiles into a single, seemingly unambiguous match.
    private func selection(canRestore: (Data) -> Bool, matching accepts: (RecognitionRules) -> Bool) -> Selection {
        let eligible = candidates
        guard !eligible.isEmpty else { return .noCandidates }
        let matches = eligible.filter { accepts($0.rules) }
        guard let first = matches.first else { return .noMatch }
        guard matches.count == 1 else { return .ambiguous }
        if first.id != selectedID {
            guard let data = first.savedSettings, canRestore(data) else { return .unavailable(first.id) }
        }
        return .selected(first.id)
    }

    func previewSelection(_ sample: RecognitionRules.Sample, canRestore: (Data) -> Bool) -> Selection {
        selection(canRestore: canRestore) { sample.denial($0) == nil }
    }

    func automaticSelectionResult(network: String?, distances: (RecognitionRules) -> [UUID: Double],
                                  signals: [String: Int], macID: UUID, canRestore: (Data) -> Bool) -> Selection {
        selection(canRestore: canRestore) { rules in
            rules.denial(network: network, distances: distances(rules), signals: signals, macID: macID) == nil
        }
    }

    init(migrating rules: RecognitionRules = RecognitionRules()) {
        // Materialize legacy coordinates once so their identity is stable.
        var migrated = rules
        migrated.networks = rules.networks
        migrated.places = rules.locations ?? rules.places.map {
            RecognitionLocation(name: $0.name, latitude: $0.latitude, longitude: $0.longitude, radius: $0.radius)
        }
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
    // nil is a pre-label document. An empty map explicitly restores defaults.
    var notchText: [String: String]? = nil

}
