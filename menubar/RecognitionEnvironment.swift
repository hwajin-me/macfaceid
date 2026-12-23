import SwiftUI
import CoreLocation
import CoreWLAN
import IOBluetooth
import IOKit
import LocalAuthentication

final class RecognitionEnvironment: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = RecognitionEnvironment()
    private let manager = CLLocationManager()
    private var timer: Timer?
    private let rulesKey = "recognition.rules"
    private var profilesKey: String?
    private var loading = false
    private var persistenceFailed = false
    @Published var configuration = RecognitionProfiles(migrating: RecognitionRules(enabled: false)) {
        didSet {
            guard !loading, configuration != oldValue else { return }
            persistenceFailed = true
            if let profilesKey, configuration.isValid,
               let data = try? JSONEncoder().encode(configuration) {
                UserDefaults.standard.set(data, forKey: profilesKey)
                persistenceFailed = false
            }
            if oldValue.selectedID != configuration.selectedID || oldValue.profiles != configuration.profiles {
                invalidatePhoneSample()
            }
            configureLocation()
            evaluate()
            updateTimer()
        }
    }
    var rules: RecognitionRules {
        get {
            guard configuration.isValid, let index = configuration.activeIndex else {
                return RecognitionRules(enabled: false)
            }
            return configuration.profiles[index].rules
        }
        set {
            guard let index = configuration.activeIndex else { return }
            configuration.profiles[index].rules = newValue
        }
    }
    var profileName: String {
        get { configuration.activeIndex.map { configuration.profiles[$0].name } ?? "" }
        set {
            guard let index = configuration.activeIndex else { return }
            configuration.profiles[index].name = newValue
        }
    }

    func addProfile() {
        let profile = RecognitionProfile(name: L("ui.mugshot-new-profile"), rules: RecognitionRules(enabled: false))
        var updated = configuration
        updated.profiles.append(profile)
        updated.selectedID = profile.id
        configuration = updated
    }

    func removeProfile() {
        guard let index = configuration.activeIndex else { return }
        var updated = configuration
        updated.profiles.remove(at: index)
        // Never silently switch to a potentially less restrictive profile.
        updated.selectedID = nil
        configuration = updated
    }

    private static func localProfilesKey() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let identity = IORegistryEntryCreateCFProperty(
            service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String, !identity.isEmpty else { return nil }
        return "recognition.profiles.v1." + identity
    }
    @Published private(set) var denial: String? = "cond.checking"
    @Published private(set) var fix: CLLocation?
    @Published private(set) var network: String?
    @Published private(set) var devices: [String: String] = [:]
    var allowed: Bool { denial == nil }
    var changed: ((Bool) -> Void)?

    func start() {
        guard !started else { return }
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        profilesKey = Self.localProfilesKey()
        loading = true
        if let profilesKey {
            if let data = UserDefaults.standard.data(forKey: profilesKey) {
                if let stored = try? JSONDecoder().decode(RecognitionProfiles.self, from: data), stored.isValid {
                    configuration = stored
                }
                // Corrupt data stays untouched and recognition remains disabled.
            } else if UserDefaults.standard.object(forKey: profilesKey) == nil,
                      !UserDefaults.standard.bool(forKey: profilesKey + ".initialized") {
                let legacy: RecognitionRules
                if let data = UserDefaults.standard.data(forKey: rulesKey) {
                    legacy = (try? JSONDecoder().decode(RecognitionRules.self, from: data))
                        ?? RecognitionRules(enabled: false)
                } else {
                    legacy = RecognitionRules(enabled: UserDefaults.standard.object(forKey: rulesKey) == nil)
                }
                configuration = RecognitionProfiles(migrating: legacy)
                if let data = try? JSONEncoder().encode(configuration) {
                    UserDefaults.standard.set(data, forKey: profilesKey)
                }
                // Keep the original rules intact as a migration backup.
            }
            if UserDefaults.standard.data(forKey: profilesKey) != nil {
                UserDefaults.standard.set(true, forKey: profilesKey + ".initialized")
            }
        }
        loading = false
        configureLocation()
        evaluate()
        started = true
        updateTimer()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    private var started = false
    /// Polls only while there is a rule to poll for.
    private func updateTimer() {
        guard started, rules.enabled, rules.location || rules.wifi || rules.phone else { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.evaluate() }
        timer?.tolerance = 1
    }

    @objc private func woke() { fix = nil; invalidatePhoneSample(); evaluate() }

    private var phoneEpoch = UUID()
    private var readingPhones = false
    private var completedAt = -Double.infinity
    private var sampledAt = -Double.infinity
    private var phoneSignals = [String: Int]()

    private func invalidatePhoneSample() {
        phoneEpoch = UUID()
        completedAt = -Double.infinity
        sampledAt = -Double.infinity
        phoneSignals.removeAll()
    }

    private func refreshPhones(_ addresses: Set<String>) {
        guard !readingPhones, (ProcessInfo.processInfo.systemUptime - completedAt) >= 2 else { return }
        readingPhones = true
        let epoch = phoneEpoch, startedAt = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var names = [String: String](), readings = [String: Int]()
            for device in IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [] {
                guard let address = device.addressString else { continue }
                names[address] = device.nameOrAddress
                if addresses.contains(address), device.isConnected() { readings[address] = Int(device.rawRSSI()) }
            }
            DispatchQueue.main.async { [weak self, names, readings] in
                guard let self else { return }
                self.readingPhones = false
                guard epoch == self.phoneEpoch else { return }
                self.completedAt = ProcessInfo.processInfo.systemUptime
                self.sampledAt = startedAt
                self.phoneSignals = readings
                if self.devices != names { self.devices = names }
                self.evaluate()
            }
        }
    }

    private func configureLocation() {
        guard rules.enabled && (rules.location || rules.wifi) else {
            manager.stopUpdatingLocation()
            fix = nil
            return
        }
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        if rules.location { manager.pausesLocationUpdatesAutomatically = false; manager.startUpdatingLocation() } else { manager.stopUpdatingLocation() }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        fix = nil
        evaluate()
    }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        fix = locations.last
        evaluate()
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        fix = nil
        evaluate()
    }

    private func evaluate() {
        let authorized = manager.authorizationStatus == .authorizedAlways
        let rules = profilesKey == nil || persistenceFailed ? RecognitionRules(enabled: false) : self.rules
        let ssid = rules.enabled && rules.wifi && authorized ? CWWiFiClient.shared().interface()?.ssid() : nil
        if network != ssid { network = ssid }
        var distances = [UUID: Double]()
        if rules.location, authorized, let fix, abs(fix.timestamp.timeIntervalSinceNow) < 120,
           fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0,
           CLLocationCoordinate2DIsValid(fix.coordinate) {
            for place in rules.places where place.isValid {
                distances[place.id] = fix.distance(from: CLLocation(
                    latitude: place.latitude, longitude: place.longitude)) + fix.horizontalAccuracy
            }
        }
        if rules.enabled && rules.phone { refreshPhones(Set(rules.phones)) }
        let signals = (ProcessInfo.processInfo.systemUptime - sampledAt) < 5 ? phoneSignals : [:]
        let reason = rules.denial(network: network, distances: distances, signals: signals)
        let before = allowed
        if denial != reason { denial = reason }
        if before != allowed { changed?(allowed) }
    }
}

/// Access conditions, as sections of the settings Form.
struct RecognitionOptions: View {
    @ObservedObject var monitor = RecognitionEnvironment.shared
    @State private var presetStatus = ""
    @State private var restoring = false

    private func applyPreset(_ profile: RecognitionProfile) {
        guard !restoring, let data = profile.savedSettings,
              let preset = try? JSONDecoder().decode(SyncOptions.self, from: data), preset.valid else { return }
        restoring = true
        Task { @MainActor in
            defer { restoring = false }
            let granted = try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: "Apply saved Mugshot appearance, recognition and security settings")
            guard granted == true, let index = monitor.configuration.activeIndex,
                  monitor.configuration.profiles[index] == profile, NSApp.isActive else { return }
            preset.apply(sameDevice: true)
            HelperManager.shared.scheduleSeal()
            (NSApp.delegate as? AppController)?.restartDaemonIfChanged()
            presetStatus = "Applied · " + profile.name
        }
    }

    /// `denial` is a localization key; listed literally so check-i18n sees every key.
    private var status: String {
        switch monitor.denial {
        case nil: return L("cond.allowed")
        case "cond.checking": return L("cond.checking")
        case "cond.off": return L("cond.off")
        case "cond.wifi.waiting": return L("cond.wifi.waiting")
        case "cond.location.outside": return L("cond.location.outside")
        case "cond.phone.waiting": return L("cond.phone.waiting")
        case let other?: return L(other)
        }
    }

    var body: some View {
        Section {
            Text(L("ui.mugshot-profiles")).font(.headline)
            Text(L("ui.mugshot-local"))
                .font(.caption).foregroundStyle(.secondary)
            Picker(L("ui.mugshot-profile"), selection: $monitor.configuration.selectedID) {
                Text(L("ui.mugshot-paused")).tag(nil as UUID?)
                ForEach(monitor.configuration.profiles) { profile in
                    Text(profile.name).tag(Optional(profile.id))
                }
            }
            if monitor.configuration.activeIndex != nil {
                TextField(L("ui.mugshot-profile-name"), text: $monitor.profileName)
            }
            HStack {
                Button(L("ui.mugshot-add-profile")) { monitor.addProfile() }
                Button(L("ui.mugshot-remove-profile"), role: .destructive) { monitor.removeProfile() }
                    .disabled(monitor.configuration.activeIndex == nil)
            }
            if let index = monitor.configuration.activeIndex {
                let profile = monitor.configuration.profiles[index]
                HStack {
                    Button("Save current settings") {
                        let options = SyncOptions(Settings.shared)
                        guard options.valid, let data = try? JSONEncoder().encode(options),
                              let current = monitor.configuration.activeIndex,
                              monitor.configuration.profiles[current].id == profile.id else { return }
                        monitor.configuration.profiles[current].savedSettings = data
                        presetStatus = "Saved · " + profile.name
                    }
                    Button("Apply saved settings…") { applyPreset(profile) }
                        .disabled(profile.savedSettings == nil || restoring)
                }
                Text("Access conditions switch immediately. Apply other saved settings separately.")
                    .font(.caption).foregroundStyle(.secondary)
                if !presetStatus.isEmpty { Text(presetStatus).font(.caption) }
            }
            Toggle(L("cond.enabled"), isOn: $monitor.rules.enabled)
                .disabled(monitor.configuration.activeIndex == nil)
            Label(status, systemImage: monitor.allowed ? "checkmark.circle.fill" : "pause.circle.fill")
                .foregroundStyle(monitor.allowed ? Brand.statusGreen : .secondary)
        } footer: {
            Text(L("cond.intro"))
        }

        Group { conditions }.disabled(!monitor.rules.enabled)
    }

    @ViewBuilder private var conditions: some View {
        Section {
            Toggle(L("cond.wifi"), isOn: $monitor.rules.wifi)
            if monitor.rules.wifi {
                ForEach(monitor.rules.networks.indices, id: \.self) { index in
                    HStack {
                        TextField(L("cond.wifi.ssid"), text: Binding(
                            get: { monitor.rules.networks.indices.contains(index) ? monitor.rules.networks[index] : "" },
                            set: { if monitor.rules.networks.indices.contains(index) { monitor.rules.networks[index] = $0 } }
                        ))
                        Button(L("ui.mugshot-remove"), role: .destructive) { monitor.rules.networks.remove(at: index) }
                    }
                }
                HStack {
                    Button(L("ui.mugshot-add-wifi")) { monitor.rules.networks.append("") }
                    Button(L("cond.wifi.current")) {
                        guard let network = monitor.network, !network.isEmpty,
                              !monitor.rules.networks.contains(network) else { return }
                        monitor.rules.networks.append(network)
                    }
                    .disabled(monitor.network == nil)
                }
            }
        }

        Section {
            Toggle(isOn: $monitor.rules.location) {
                SettingLabel(title: L("cond.location"), detail: L("cond.location.help"))
            }
            if monitor.rules.location {
                ForEach($monitor.rules.places) { $place in
                    VStack(alignment: .leading) {
                        TextField(L("ui.mugshot-place"), text: $place.name)
                        HStack {
                            TextField(L("ui.mugshot-lat"), value: $place.latitude, format: .number)
                            TextField(L("ui.mugshot-lng"), value: $place.longitude, format: .number)
                        }
                        TextField(L("ui.mugshot-radius"), value: $place.radius, format: .number)
                        Button(L("ui.mugshot-remove-location"), role: .destructive) {
                            monitor.rules.places.removeAll { $0.id == place.id }
                        }
                    }
                }
                Button(L("ui.mugshot-add-location")) {
                    guard let fix = monitor.fix,
                          abs(fix.timestamp.timeIntervalSinceNow) < 120,
                          fix.horizontalAccuracy >= 0,
                          CLLocationCoordinate2DIsValid(fix.coordinate) else { return }
                    monitor.rules.places.append(RecognitionLocation(
                        name: "Location \(monitor.rules.places.count + 1)",
                        latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude))
                }
                .disabled(monitor.fix == nil)
                Text(L("ui.mugshot-match"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }

        Section {
            Toggle(isOn: $monitor.rules.phone) {
                SettingLabel(title: L("cond.phone"), detail: L("cond.phone.help"))
            }
            if monitor.rules.phone {
                ForEach(monitor.rules.phones, id: \.self) { phone in
                    HStack {
                        Text(monitor.devices[phone] ?? phone)
                        Spacer()
                        Button(L("ui.mugshot-remove"), role: .destructive) { monitor.rules.phones.removeAll { $0 == phone } }
                    }
                }
                ForEach(monitor.devices.keys.sorted(), id: \.self) { address in
                    if !monitor.rules.phones.contains(address) {
                        Button("Add \(monitor.devices[address] ?? address)") {
                            monitor.rules.phones.append(address)
                        }
                    }
                }
                Text(L("ui.mugshot-signal"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
