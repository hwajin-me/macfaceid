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

    /// Why recognition is paused, as a localization key (`cond.*`), or nil when allowed.
    func denial(network: String?, distance: Double?, signal: Int?) -> String? {
        guard enabled else { return "cond.off" }
        if wifi && (ssid.isEmpty || network != ssid) { return "cond.wifi.waiting" }
        if location {
            guard let distance, distance >= 0, distance <= radius else { return "cond.location.outside" }
        }
        if phone {
            guard !address.isEmpty, let signal, (-65 ... -1).contains(signal) else { return "cond.phone.waiting" }
        }
        return nil
    }
}

// Only portable preferences. Never replicate credentials, biometrics, local grants or device identifiers.
struct PortablePreferences: Codable, Equatable {
    let hud: Bool
    let modal: Bool
    let scanOnHover: Bool
    let scanOnLockInput: Bool
}
