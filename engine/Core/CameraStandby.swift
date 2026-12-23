import Foundation

/// A profile can have several alternatives. Only the camera and power filters
/// of locally matching rules cross the process boundary.
struct CameraStandby: Codable, Equatable {
    enum Power: String, Codable, CaseIterable { case external, charging, battery, always }
    enum Target: String, Codable, CaseIterable { case builtIn, device, name, any }
    struct Filter: Codable, Equatable {
        var power = Power.external
        var target = Target.builtIn
        var deviceID = ""
        var name = ""

        func matches(builtIn: Bool, id: String, label: String, external: Bool?, charging: Bool) -> Bool {
            switch power {
            case .external: guard external == true else { return false }
            case .battery: guard external == false else { return false }
            case .charging: guard external == true && charging else { return false }
            case .always: break
            }
            switch target {
            case .builtIn: return builtIn
            case .any: return true
            case .device: return !deviceID.isEmpty && deviceID == id
            case .name:
                let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
                return !text.isEmpty && label.localizedCaseInsensitiveContains(text)
            }
        }
    }
    struct Rule: Codable, Equatable, Identifiable {
        var id = UUID()
        var mac: UUID?
        var place: UUID?
        var filter = Filter()
    }
    var enabled = false
    var rules = [Rule()]

    static let limit = 32
    var valid: Bool {
        rules.count <= Self.limit && Set(rules.map(\.id)).count == rules.count &&
            rules.allSatisfy { $0.filter.name.count <= 128 && $0.filter.name.utf8.count <= 1024 &&
                $0.filter.deviceID.utf8.count <= 512 }
    }

    func filters(mac: UUID, places: Set<UUID>) -> [Filter] {
        guard enabled, valid else { return [] }
        return rules.filter { rule in
            (rule.mac == nil || rule.mac == mac) && (rule.place.map(places.contains) ?? true)
        }.map(\.filter)
    }
    static func load() -> Self {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "faceid.cameraStandby") {
            guard let saved = try? JSONDecoder().decode(Self.self, from: data), saved.valid else { return Self() }
            return saved
        }
        return Self(enabled: d.bool(forKey: "faceid.cameraKeepOnAC"))
    }
}
