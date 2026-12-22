import Foundation
import Combine

// Stand-in for the app's localization (Branding.swift).
func L(_ key: String) -> String { key }

// Stand-in for app-only preferences. No real defaults or iCloud data are used.
final class Settings {
    static let shared = Settings()
    var modal = false, hud = true, scanOnHover = false, scanOnLockInput = false
}

@main
struct PolicyTests {
    static func main() throws {
        var rules = RecognitionRules()
        func permits(_ network: String? = nil, _ distance: Double? = nil, _ signal: Int? = nil) -> Bool {
            rules.denial(network: network, distance: distance, signal: signal) == nil
        }
        precondition(permits())
        rules.enabled = false
        precondition(!permits())
        rules.enabled = true
        rules.wifi = true
        precondition(!permits(""))
        rules.ssid = "Office"
        precondition(!permits() && !permits("office") && permits("Office"))
        rules.location = true
        precondition(!permits("Office") && !permits("Office", 201) && permits("Office", 200))
        rules.phone = true
        precondition(!permits("Office", 100, -40))
        rules.address = "paired-phone"
        precondition(!permits("Office", 100) && !permits("Office", 100, 127))
        precondition(!permits("Office", 100, -66) && permits("Office", 100, -65))
        precondition(!permits("Other", 100, -40) && !permits("Office", 201, -40))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("test.json")
        let a = PortablePreferences(hud: true, modal: false, scanOnHover: true, scanOnLockInput: false)
        let b = PortablePreferences(hud: false, modal: true, scanOnHover: false, scanOnLockInput: true)
        let first = try PreferenceSync.reconcile(url: url, local: a, previous: nil)
        let imported = try PreferenceSync.reconcile(url: url, local: b, previous: nil)
        let changed = try PreferenceSync.reconcile(url: url, local: b, previous: a)
        let repeated = try PreferenceSync.reconcile(url: url, local: a, previous: a)
        precondition(first == a && imported == a && changed == b && repeated == b)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Bool]
        precondition(Set(object.keys) == ["hud", "modal", "scanOnHover", "scanOnLockInput"])
        // Independent edits from two Macs survive a single coordinated merge.
        try JSONEncoder().encode(a).write(to: url, options: .atomic)
        let remoteEdit = PortablePreferences(hud: false, modal: false, scanOnHover: true, scanOnLockInput: false)
        let localEdit = PortablePreferences(hud: true, modal: true, scanOnHover: true, scanOnLockInput: false)
        try JSONEncoder().encode(remoteEdit).write(to: url, options: .atomic)
        let merged = try PreferenceSync.reconcile(url: url, local: localEdit, previous: a)
        precondition(!merged.hud && merged.modal && merged.scanOnHover && !merged.scanOnLockInput)
        let stable = try PreferenceSync.reconcile(url: url, local: merged, previous: merged)
        precondition(stable == merged)
        try Data("invalid".utf8).write(to: url)
        do {
            _ = try PreferenceSync.reconcile(url: url, local: b, previous: a)
            fatalError("Corrupt document overwritten")
        } catch is DecodingError {}
        print("Recognition rules and settings document OK")
    }
}
