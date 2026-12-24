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
        var queue = ProfileSwitchQueue()
        let firstSwitch = queue.schedule()
        let secondSwitch = queue.schedule()
        precondition(!queue.consume(firstSwitch))
        precondition(queue.consume(secondSwitch) && !queue.consume(secondSwitch))
        let withdrawn = queue.schedule()
        queue.cancel()
        precondition(!queue.consume(withdrawn))
        let sampleMac = UUID()
        var sample = RecognitionRules(wifi: true, ssid: "Lab", location: true, latitude: 0,
                                      longitude: 0, phone: true, address: "A", macIDs: [sampleMac])
        let original = sample
        precondition(sample.preview(.match, on: sampleMac) == nil)
        precondition(sample.preview(.mac, on: sampleMac) == "cond.mac.waiting")
        precondition(sample.preview(.wifi, on: sampleMac) == "cond.wifi.waiting")
        precondition(sample.preview(.location, on: sampleMac) == "cond.location.outside")
        precondition(sample.preview(.phone, on: sampleMac) == "cond.phone.waiting")
        precondition(sample == original)
        // Coordinates from the original document match live distances, asked for separately.
        let legacy = RecognitionRules(location: true, latitude: 1, longitude: 2)
        precondition(legacy.denial(network: nil, distances: [legacy.places[0].id: 10], signals: [:]) == nil)
        precondition(RecognitionProfiles(migrating: legacy).profiles[0].rules.places[0].id != legacy.places[0].id)
        sample.networks = []
        precondition(sample.preview(.match, on: sampleMac) == "cond.wifi.waiting")
        sample.wifi = false
        precondition(sample.preview(.wifi, on: sampleMac) == nil)
        precondition(!sample.previewScenarios.contains(.wifi))
        precondition(RecognitionRules().previewScenarios == [.match])
        sample.enabled = false
        precondition(sample.preview(.match, on: sampleMac) == "cond.off")
        let validPreset = Data([1])
        func canRestore(_ data: Data) -> Bool { data == validPreset }
        var shared = RecognitionProfiles(migrating: original)
        let reading = original.sample(.match, on: sampleMac)
        precondition(shared.previewSelection(reading, canRestore: canRestore) == .noCandidates)
        shared.profiles[0].automatic = true
        let chosen = RecognitionProfiles.Selection.selected(shared.profiles[0].id)
        precondition(shared.previewSelection(reading, canRestore: canRestore) == chosen)
        precondition(shared.previewSelection(original.sample(.wifi, on: sampleMac), canRestore: canRestore) == .noMatch)
        shared.profiles.append(RecognitionProfile(name: "Duplicate", rules: shared.profiles[0].rules, automatic: true))
        precondition(shared.previewSelection(reading, canRestore: canRestore) == .ambiguous)
        shared.profiles[1].rules.locations?[0].latitude = 10
        precondition(shared.previewSelection(reading, canRestore: canRestore) == chosen)
        shared.profiles[1].rules.location = false
        shared.profiles[1].rules.networks = ["Other"]
        precondition(shared.previewSelection(reading, canRestore: canRestore) == chosen)
        shared.profiles[0].rules.enabled = false
        precondition(shared.previewSelection(reading, canRestore: canRestore) == .noMatch)
        // The selected profile is already active and needs no stored preset.
        // Other matches require a usable preset, including after a profile was deleted.
        shared.profiles[1].rules.networks = original.networks
        let target = shared.profiles[1].id
        func checkSelection(_ expected: RecognitionProfiles.Selection) {
            precondition(shared.previewSelection(reading, canRestore: canRestore) == expected)
            precondition(shared.automaticSelectionResult(network: reading.network, distances: reading.distances,
                signals: reading.signals, macID: sampleMac, canRestore: canRestore) == expected)
        }
        checkSelection(.unavailable(target))
        shared.profiles[1].savedSettings = Data()
        checkSelection(.unavailable(target))
        shared.profiles[1].savedSettings = validPreset
        checkSelection(.selected(target))
        shared.profiles[0].rules.enabled = true
        checkSelection(.ambiguous)
        shared.profiles[1].automatic = false
        checkSelection(chosen)
        shared.selectedID = nil
        checkSelection(.unavailable(shared.profiles[0].id))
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

        let home = RecognitionLocation(name: "Home", latitude: 1, longitude: 2)
        let work = RecognitionLocation(name: "Office", latitude: 3, longitude: 4, radius: 75)
        rules.places = [home, work]
        rules.networks = ["Home", "Office"]
        rules.phones = ["phone-a", "phone-b"]
        let profiles = RecognitionProfiles(migrating: rules)
        let data = try JSONEncoder().encode(profiles)
        let restored = try JSONDecoder().decode(RecognitionProfiles.self, from: data)
        precondition(restored.isValid && restored == profiles)
        // Legacy profiles stay manual. Automatic selection requires one unambiguous match.
        let mac = UUID()
        var automatic = restored
        precondition(automatic.candidates.isEmpty)
        automatic.profiles[0].automatic = true
        automatic.profiles[0].rules.macIDs = [mac, UUID()]
        func match(_ id: UUID, _ wifi: String? = "Home", _ distance: Double = 40, _ signal: Int = -50) -> UUID? {
            let result = automatic.automaticSelectionResult(network: wifi, distances: { _ in [home.id: distance] },
                signals: ["phone-a": signal], macID: id, canRestore: canRestore)
            guard case let .selected(match) = result else { return nil }
            return match
        }
        precondition(match(mac) == restored.selectedID)
        precondition(match(UUID()) == nil && match(mac, nil) == nil)
        precondition(match(mac, "Home", 201) == nil && match(mac, "Home", 50, -75) == nil)
        automatic.profiles.append(RecognitionProfile(name: "Other", rules: rules, automatic: true))
        precondition(match(mac) == nil)
        automatic.profiles[1].rules.enabled = false
        precondition(match(mac) == restored.selectedID)
        automatic.profiles[0].rules.macIDs = []
        precondition(match(mac) == nil)
        let encoded = try JSONEncoder().encode(automatic)
        let decoded = try JSONDecoder().decode(RecognitionProfiles.self, from: encoded)
        precondition(decoded == automatic)
        for network in ["Home", "Office"] {
            for phone in rules.phones {
                for place in rules.places {
                    let distances = [place.id: place.radius]
                    let signals = [phone: -65]
                    precondition(rules.denial(network: network, distances: distances, signals: signals) == nil)
                    precondition(rules.denial(network: nil, distances: distances, signals: signals) != nil)
                    precondition(rules.denial(network: network, distances: [:], signals: signals) != nil)
                    precondition(rules.denial(network: network, distances: distances, signals: [:]) != nil)
                }
            }
        }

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
        // 1. Every selectable scene has a complete, nonempty factory preview.
        precondition(Set(HUDText.keys).count == HUDText.keys.count)
        for state in HUDText.states {
            for source in HUDText.contexts {
                let request = HUDText.samples[source]!
                precondition(HUDText.context(request) == source)
                let lines = HUDText.resolve(state, request: request, values: [:])
                precondition(!lines.title.isEmpty && !lines.message.isEmpty)
                precondition(lines == HUDText.defaults(state, request: request))
            }
        }
        // 2. Request-specific copy and failure overrides cannot bleed across contexts.
        let title = "notchText.keychain.title", message = "notchText.scan.message"
        let labels = [title: "Keys", message: "Scan", "notchText.failure.message": "Retry"]
        precondition(HUDText.resolve("scan", request: "Keychain", values: labels).title == "Keys")
        precondition(HUDText.resolve("scan", request: "sudo", values: labels).title == "sudo")
        precondition(HUDText.resolve("mismatch", request: "Keychain", values: labels).message == "Retry")
        precondition(HUDText.resolve("turn", request: "Keychain", values: labels).message != "Scan")
        // 3. Single-line, bounded Unicode. No bidi override or injected line breaks.
        precondition(HUDText.bounded("A\u{202E}B\nC\0") == "AB C")
        precondition(HUDText.bounded(String(repeating: "가", count: 100)).count == 64)
        precondition(HUDText.bounded(String(repeating: "👩🏽‍💻", count: 50)).utf8.count <= 256)
        // 4. Legacy import, concurrent edits and explicit reset.
        var initial = a
        initial.notchText = labels
        try JSONEncoder().encode(a).write(to: url)
        let upgraded = try PreferenceSync.reconcile(url: url, local: initial, previous: nil)
        precondition(upgraded == initial)
        // First sync: labels only this Mac has survive, the shared ones follow the file.
        var other = a
        other.notchText = [message: "Shared"]
        try JSONEncoder().encode(other).write(to: url)
        let joined = try PreferenceSync.reconcile(url: url, local: initial, previous: nil)
        precondition(joined.notchText?[message] == "Shared" && joined.notchText?[title] == initial.notchText?[title])
        var left = initial, right = initial
        left.notchText?[message] = "Local"
        right.notchText?[title] = nil
        try JSONEncoder().encode(right).write(to: url)
        let combined = try PreferenceSync.reconcile(url: url, local: left, previous: initial)
        precondition(combined.notchText?[message] == "Local" && combined.notchText?[title] == nil)
        var typing = initial
        typing.notchText?[message] = "Still typing"
        let inFlight = PreferenceSync.merge(local: typing, remote: combined, previous: initial, preferLocal: true)
        precondition(inFlight.notchText?[message] == "Still typing" && inFlight.notchText?[title] == nil)
        // A profile switch while syncing must not pass older values for an edit.
        let live = Settings.shared
        PreferenceSync.shared.keepingShared(syncing: true) { live.hud = false; live.scanOnHover = true }
        precondition(live.hud && !live.scanOnHover)
        PreferenceSync.shared.keepingShared(syncing: false) { live.hud = false }
        precondition(!live.hud)
        live.hud = true
        let suite = "MugshotTests." + UUID().uuidString
        let isolated = UserDefaults(suiteName: suite)!
        defer { isolated.removePersistentDomain(forName: suite) }
        precondition(HUDText.legacyKeys.isDisjoint(with: HUDText.additionalKeys))
        precondition(HUDText.legacyKeys.count == 16 && HUDText.additionalKeys.count == 24)
        isolated.set("Typing ", forKey: "faceid." + title)
        HUDText.restore([title: "Typing"], keys: [title], to: isolated)
        precondition(isolated.string(forKey: "faceid." + title) == "Typing ", "a space being typed stays")
        HUDText.restore([title: "Keys"], keys: HUDText.additionalKeys, to: isolated)
        HUDText.restore(nil, keys: HUDText.additionalKeys, to: isolated)
        precondition(HUDText.read(isolated)[title] == "Keys")
        HUDText.restore([:], keys: HUDText.additionalKeys, to: isolated)
        precondition(HUDText.read(isolated).isEmpty)
        // 5. Reject unrecognized settings or malformed text without rewriting the file.
        for invalid in [["other": "x"], [title: "x\ny"], [title: String(repeating: "x", count: 65)]] {
            right.notchText = invalid
            let data = try JSONEncoder().encode(right)
            try data.write(to: url)
            do {
                _ = try PreferenceSync.reconcile(url: url, local: initial, previous: initial)
                fatalError("Invalid custom text accepted")
            } catch CocoaError.fileReadCorruptFile {}
            let untouched = try Data(contentsOf: url)
            precondition(untouched == data)
        }
        // A pipe or a link in its place is refused at once: opening a pipe would wait for ever.
        let odd = url.deletingLastPathComponent().appendingPathComponent("odd-" + UUID().uuidString)
        for make in [{ _ = mkfifo(odd.path, 0o600) }, { _ = symlink(url.path, odd.path) }] {
            make()
            defer { unlink(odd.path) }
            do {
                _ = try PreferenceSync.reconcile(url: odd, local: initial, previous: initial)
                fatalError("Not a regular file, yet accepted")
            } catch CocoaError.fileReadCorruptFile {}
        }
        try Data("invalid".utf8).write(to: url)
        do {
            _ = try PreferenceSync.reconcile(url: url, local: b, previous: a)
            fatalError("Corrupt document overwritten")
        } catch is DecodingError {}
        print("Recognition rules and settings document OK")
    }
}
