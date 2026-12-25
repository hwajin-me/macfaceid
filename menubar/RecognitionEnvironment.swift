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
            let previousRules = oldValue.activeIndex.map { oldValue.profiles[$0].rules }
            if !persistenceFailed, oldValue.automaticSelection == configuration.automaticSelection,
               oldValue.selectedID == configuration.selectedID, previousRules == rules,
               !automatic, !Settings.shared.standby.active { return }
            if !automatic || oldValue.automaticSelection != configuration.automaticSelection {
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

    // The same app-scoped ID is used by encrypted profile exports.
    let macID: UUID = {
        let defaults = UserDefaults.standard
        if let text = defaults.string(forKey: "faceid.syncDeviceID"), let id = UUID(uuidString: text) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: "faceid.syncDeviceID")
        return id
    }()

    private var switching = false
    var automatic: Bool { configuration.automaticSelection == true }

    func saveCurrentSettings() {
        guard !switching, let index = configuration.activeIndex else { return }
        let options = SyncOptions(Settings.shared)
        guard options.valid, let data = try? JSONEncoder().encode(options) else { return }
        configuration.profiles[index].savedSettings = data
    }

    static func canRestore(_ data: Data) -> Bool {
        (try? JSONDecoder().decode(SyncOptions.self, from: data))?.valid == true
    }

    @MainActor func activate(_ id: UUID?) {
        guard !switching, id != configuration.selectedID else { return }
        var updated = configuration
        if let current = updated.activeIndex {
            let options = SyncOptions(Settings.shared)
            guard options.valid, let data = try? JSONEncoder().encode(options) else {
                setDenial("cond.off")
                return
            }
            updated.profiles[current].savedSettings = data
        }
        updated.selectedID = id
        var preset: SyncOptions?
        if let index = updated.activeIndex, let data = updated.profiles[index].savedSettings {
            guard let decoded = try? JSONDecoder().decode(SyncOptions.self, from: data), decoded.valid else {
                setDenial("cond.off")
                return
            }
            preset = decoded
        }
        switching = true
        setDenial("cond.checking")
        if let preset { applySettings(preset) }
        configuration = updated
        switching = false
        evaluate()
    }

    @MainActor func restore(_ preset: SyncOptions) {
        switching = true
        setDenial("cond.checking")
        applySettings(preset)
        switching = false
        evaluate()
    }

    @MainActor private func applySettings(_ preset: SyncOptions) {
        waitingForSeal = true
        PreferenceSync.shared.keepingShared { preset.apply(sameDevice: true) }
        let helper = HelperManager.shared
        helper.refreshSealState()
        waitingForSeal = helper.sealNeedsAttention
        if waitingForSeal { helper.scheduleSeal(threshold: Settings.shared.threshold) }
    }

    func addProfile() {
        saveCurrentSettings()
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
                } else {
                    // Recognition remains disabled. The next edit replaces what could not be read: keep it.
                    UserDefaults.standard.set(data, forKey: profilesKey + ".unreadable")
                }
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
        NotificationCenter.default.addObserver(self, selector: #selector(sealChanged),
            name: HelperManager.sealChanged, object: nil)
        if waitingForSeal { HelperManager.shared.refreshSealState() }
        configureLocation()
        evaluate()
        started = true
        updateTimer()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(woke),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    var needsApproval: Bool { waitingForSeal }
    private var waitingForSeal = UserDefaults.standard.bool(forKey: "recognition.pendingProfileSeal") {
        didSet { UserDefaults.standard.set(waitingForSeal, forKey: "recognition.pendingProfileSeal") }
    }
    @objc private func sealChanged() {
        guard !switching, waitingForSeal, !HelperManager.shared.sealNeedsAttention else { return }
        waitingForSeal = false
        evaluate()
    }

    private var started = false
    var standbyPlaces: [RecognitionLocation] {
        var seen = Set<UUID>()
        return configuration.profiles.flatMap { $0.rules.places }.filter { $0.isValid && seen.insert($0.id).inserted }
    }
    private(set) var standbyValue = ""
    func standbyChanged() {
        guard started else { return }
        configureLocation()
        evaluate()
        updateTimer()
    }

    private var monitoredRules: [RecognitionRules] {
        var result = automatic ? configuration.candidates.map(\.rules) : [rules].filter(\.enabled)
        let policy = Settings.shared.standby
        if policy.enabled, !policy.alwaysOn, policy.rules.contains(where: { $0.place != nil }) {
            result.append(RecognitionRules(location: true, locations: standbyPlaces))
        }
        return result
    }
    /// Polls only while there is a rule to poll for.
    private func updateTimer() {
        guard started, monitoredRules.contains(where: { $0.location || $0.wifi || $0.phone }) else { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.evaluate() }
        timer?.tolerance = 1
    }

    /// Where camera standby last found this Mac. A stationary Mac can go minutes without a new
    /// fix, and each change of standby restarts the engine. Never used to allow recognition.
    private var lastInside: (places: [RecognitionLocation], at: TimeInterval)?
    private static let insideGrace: TimeInterval = 300

    @objc private func woke() { fix = nil; lastInside = nil; invalidatePhoneSample(); evaluate() }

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
        guard monitoredRules.contains(where: { $0.location || $0.wifi }) else {
            manager.stopUpdatingLocation()
            fix = nil
            lastInside = nil
            return
        }
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        if monitoredRules.contains(where: { $0.location }) { manager.pausesLocationUpdatesAutomatically = false; manager.startUpdatingLocation() } else { manager.stopUpdatingLocation() }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        fix = nil
        lastInside = nil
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

    private var profileSwitch = ProfileSwitchQueue()
    private func evaluate() {
        profileSwitch.cancel()
        guard !switching else { return }
        guard profilesKey != nil, !persistenceFailed else { setDenial("cond.off"); return }
        let watched = monitoredRules
        let authorized = manager.authorizationStatus == .authorizedAlways
        let ssid = watched.contains(where: { $0.wifi }) && authorized ? CWWiFiClient.shared().interface()?.ssid() : nil
        if network != ssid { network = ssid }
        func distances(_ rule: RecognitionRules) -> [UUID: Double] {
            guard rule.location, authorized, let fix, abs(fix.timestamp.timeIntervalSinceNow) < 120,
                  fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0,
                  CLLocationCoordinate2DIsValid(fix.coordinate) else { return [:] }
            var values = [UUID: Double]()
            for place in rule.places where place.isValid {
                values[place.id] = fix.distance(from: CLLocation(
                    latitude: place.latitude, longitude: place.longitude)) + fix.horizontalAccuracy
            }
            return values
        }
        let placeRule = RecognitionRules(location: true, locations: standbyPlaces)
        let current = distances(placeRule)
        var inside = Set(placeRule.places.filter { (current[$0.id] ?? .infinity) <= $0.radius }.map(\.id))
        let uptime = ProcessInfo.processInfo.systemUptime
        if !current.isEmpty {
            // Counted from the fix itself, which may already be two minutes old.
            lastInside = (placeRule.places.filter { inside.contains($0.id) },
                          uptime + min(0, fix?.timestamp.timeIntervalSinceNow ?? 0))
        } else if authorized, let last = lastInside, uptime - last.at < Self.insideGrace {
            // A place edited since does not count.
            inside = Set(last.places.filter(placeRule.places.contains).map(\.id))
        }
        let filters = Settings.shared.standby.filters(mac: macID, places: inside)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let value = (try? encoder.encode(filters).base64EncodedString()) ?? ""
        if value != standbyValue {
            standbyValue = value
            if started {
                DispatchQueue.main.async { (NSApp.delegate as? AppController)?.restartDaemonIfChanged() }
            }
        }
        let phones = Set(watched.filter(\.phone).flatMap(\.phones))
        if watched.contains(where: { $0.phone }) { refreshPhones(phones) }
        let signals = (ProcessInfo.processInfo.systemUptime - sampledAt) < 5 ? phoneSignals : [:]
        if automatic {
            let selection = configuration.automaticSelectionResult(network: ssid, distances: distances,
                signals: signals, macID: macID, canRestore: Self.canRestore)
            let id: UUID
            switch selection {
            case .noCandidates: setDenial("prefs.noCandidates"); return
            case .noMatch: setDenial("prefs.noMatch"); return
            case .ambiguous: setDenial("prefs.ambiguous"); return
            case .unavailable: setDenial("prefs.presetUnavailable"); return
            case .selected(let match): id = match
            }
            if id != configuration.selectedID {
                setDenial("cond.checking")
                let ticket = profileSwitch.schedule()
                let original = configuration
                // Revalidate the selection after the current configuration write finishes.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.profileSwitch.consume(ticket) else { return }
                    guard self.automatic, self.configuration == original, !self.persistenceFailed,
                          self.configuration.selectedID != id else { return }
                    self.activate(id)
                }
                return
            }
        }
        guard !waitingForSeal else { setDenial("cond.checking"); return }
        setDenial(rules.denial(network: ssid, distances: distances(rules), signals: signals, macID: macID))
    }

    private func setDenial(_ reason: String?) {
        let before = allowed
        if denial != reason { denial = reason }
        if before != allowed { changed?(allowed) }
    }
}

struct AccessProfilePicker: View {
    @ObservedObject private var monitor = RecognitionEnvironment.shared
    @State private var switching = false

    var body: some View {
        Picker(L("ui.mugshot-profile"), selection: Binding(
            get: { monitor.configuration.selectedID }, set: select
        )) {
            Text(L("ui.mugshot-paused")).tag(nil as UUID?)
            ForEach(monitor.configuration.profiles) { profile in
                Text(profile.name).tag(Optional(profile.id))
            }
        }.disabled(switching || monitor.automatic)
    }

    private func select(_ id: UUID?) {
        guard !switching, id != monitor.configuration.selectedID else { return }
        let original = monitor.configuration
        guard let target = original.profiles.first(where: { $0.id == id }), target.savedSettings != nil else {
            monitor.activate(id)
            return
        }
        switching = true
        Task { @MainActor in
            defer { switching = false }
            let granted = try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: "Apply Mugshot settings for " + target.name)
            guard granted == true, NSApp.isActive, monitor.configuration == original else { return }
            monitor.activate(id)
        }
    }
}

/// Access conditions, as sections of the settings Form.
struct RecognitionOptions: View {
    @ObservedObject var monitor = RecognitionEnvironment.shared
    @State private var presetStatus = ""
    @State private var restoring = false
    @State private var macInput = ""
    @State private var removing = false

    private func setAutomatic(_ enabled: Bool) {
        guard !restoring else { return }
        let original = monitor.configuration
        restoring = true
        Task { @MainActor in
            defer { restoring = false }
            let granted = try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: "Change automatic Mugshot profile selection")
            guard granted == true, NSApp.isActive, monitor.configuration == original else { return }
            monitor.saveCurrentSettings()
            monitor.configuration.automaticSelection = enabled
        }
    }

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
            monitor.restore(preset)
            presetStatus = profile.name + " · " + (HelperManager.shared.sealNeedsAttention ? HelperManager.shared.sealMessage : "Applied")
        }
    }

    /// `denial` is a localization key; listed literally so check-i18n sees every key.
    private var status: String {
        switch monitor.denial {
        case nil: return L("cond.allowed")
        case "cond.mac.waiting": return L("cond.mac.waiting")
        case "cond.checking": return monitor.needsApproval ? L("profiles.approval") : L("cond.checking")
        case "cond.off": return monitor.automatic ? L("profiles.noMatch") : L("cond.off")
        case "cond.wifi.waiting": return L("cond.wifi.waiting")
        case "cond.location.outside": return L("cond.location.outside")
        case "cond.phone.waiting": return L("cond.phone.waiting")
        case let other?: return L(other)
        }
    }

    @State private var scenario = RecognitionRules.Scenario.match

    private var conditionPreview: some View {
        Section {
            let options = monitor.rules.previewScenarios
            let selected = options.contains(scenario) ? scenario : .match
            Picker(L("ui.preview"), selection: Binding(get: { selected }, set: { scenario = $0 })) {
                ForEach(options) { item in Text(L(item.rawValue)).tag(item) }
            }
            .onChange(of: options) { _, _ in scenario = .match }
            .onChange(of: monitor.configuration.selectedID) { _, _ in scenario = .match }
            let sample = monitor.rules.sample(selected, on: monitor.macID)
            let denial = sample.denial(monitor.rules)
            LabeledContent(monitor.profileName) {
                Label(L(denial ?? "prefs.conditionsMet"), systemImage: denial == nil ? "checkmark.circle" : "pause.circle")
                    .foregroundStyle(denial == nil ? Brand.statusGreen : mugshotWarning)
            }
            if monitor.automatic {
                LabeledContent(L("profiles.automatic")) {
                    switch monitor.configuration.previewSelection(sample, canRestore: RecognitionEnvironment.canRestore) {
                    case .noCandidates: Text(L("prefs.noCandidates"))
                    case .noMatch: Text(L("prefs.noMatch"))
                    case .ambiguous: Text(L("prefs.ambiguous")).foregroundStyle(mugshotWarning)
                    case let .unavailable(id):
                        let name = monitor.configuration.profiles.first { $0.id == id }?.name ?? ""
                        Text(name + " · " + L("prefs.presetUnavailable")).foregroundStyle(mugshotWarning)
                            .fixedSize(horizontal: false, vertical: true)
                    case let .selected(id):
                        Text(monitor.configuration.profiles.first { $0.id == id }?.name ?? L("prefs.noMatch"))
                    }
                }
            }
        } header: { Text(L("prefs.simulate")) } footer: { Text(L("prefs.simulateHelp")) }
    }

    var body: some View {
        Section {
            Toggle(L("profiles.automatic"), isOn: Binding(
                get: { monitor.automatic }, set: setAutomatic
            )).disabled(restoring || (!monitor.automatic && monitor.configuration.candidates.isEmpty))
            if monitor.automatic {
                Label(monitor.allowed ? monitor.profileName : status,
                      systemImage: monitor.allowed ? "checkmark.circle.fill" : "pause.circle")
            }
        } footer: {
            Text(L("profiles.help"))
        }
        Section {
            AccessProfilePicker()
                .onChange(of: monitor.configuration.selectedID) { _, _ in presetStatus = ""; macInput = "" }
            if monitor.configuration.activeIndex != nil {
                TextField(L("ui.mugshot-profile-name"), text: $monitor.profileName)
                    .disabled(monitor.automatic)
                Toggle(L("profiles.include"), isOn: Binding(get: {
                    guard let index = monitor.configuration.activeIndex else { return false }
                    return monitor.configuration.profiles[index].automatic == true
                }, set: { enabled in
                    guard let index = monitor.configuration.activeIndex else { return }
                    monitor.configuration.profiles[index].automatic = enabled
                })).disabled(monitor.automatic)
            }
            HStack {
                Button(L("ui.mugshot-add-profile")) { monitor.addProfile() }
                Button(L("ui.mugshot-remove-profile"), role: .destructive) { removing = true }
                    .disabled(monitor.configuration.activeIndex == nil)
                    .confirmationDialog(monitor.profileName, isPresented: $removing) {
                        Button(L("ui.mugshot-remove-profile"), role: .destructive) { monitor.removeProfile() }
                    }
            }.disabled(monitor.automatic)
        } header: {
            Label(L("ui.mugshot-profiles"), systemImage: "person.crop.rectangle.stack")
        } footer: {
            Text(L("ui.mugshot-local"))
        }
        if let index = monitor.configuration.activeIndex {
            Section {
                let profile = monitor.configuration.profiles[index]
                HStack {
                    Button(L("profiles.save")) {
                        let options = SyncOptions(Settings.shared)
                        guard options.valid, let data = try? JSONEncoder().encode(options),
                              let current = monitor.configuration.activeIndex,
                              monitor.configuration.profiles[current].id == profile.id else { return }
                        monitor.configuration.profiles[current].savedSettings = data
                        presetStatus = "Saved · " + profile.name
                    }
                    Button(L("profiles.restore")) { applyPreset(profile) }
                        .disabled(profile.savedSettings == nil || restoring)
                }
                Text(L("profiles.switchHelp"))
                    .font(.caption).foregroundStyle(.secondary)
                if !presetStatus.isEmpty { Text(presetStatus).font(.caption) }
            } header: {
                Text(monitor.profileName + " · " + L("ui.settings"))
            }
        }
        Section {
            Toggle(L("cond.enabled"), isOn: $monitor.rules.enabled)
                .disabled(monitor.automatic || monitor.configuration.activeIndex == nil)
            Label(status, systemImage: monitor.allowed ? "checkmark.circle.fill" : "pause.circle.fill")
                .foregroundStyle(monitor.allowed ? Brand.statusGreen : .secondary)
        } header: {
            Label(monitor.profileName.isEmpty ? L("ui.mugshot-paused") : monitor.profileName, systemImage: "checklist")
        } footer: {
            Text(L("cond.intro"))
        }

        if monitor.configuration.activeIndex != nil { conditionPreview }
        Group { conditions }.disabled(!monitor.rules.enabled || monitor.automatic)
    }

    @ViewBuilder private var conditions: some View {
        Section {
            Toggle(L("profiles.mac"), isOn: Binding(
                get: { monitor.rules.macIDs != nil },
                set: { monitor.rules.macIDs = $0 ? [monitor.macID] : nil }
            ))
            LabeledContent(L("profiles.thisMac"), value: monitor.macID.uuidString)
                .font(.caption).textSelection(.enabled)
            if let ids = monitor.rules.macIDs {
                ForEach(ids, id: \.self) { id in
                    HStack {
                        Text(id.uuidString).font(.system(.caption, design: .monospaced))
                        Spacer()
                        Button(L("ui.mugshot-remove"), role: .destructive) {
                            monitor.rules.macIDs?.removeAll { $0 == id }
                        }
                    }
                }
                HStack {
                    TextField(L("profiles.id"), text: $macInput)
                    Button(L("profiles.addMac")) {
                        guard let id = UUID(uuidString: macInput), !ids.contains(id) else { return }
                        monitor.rules.macIDs?.append(id)
                        macInput = ""
                    }.disabled(UUID(uuidString: macInput).map { ids.contains($0) } ?? true)
                }
            }
        }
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
                        Button(String(format: L("library.add-phone"), monitor.devices[address] ?? address)) {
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
