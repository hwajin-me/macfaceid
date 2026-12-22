import SwiftUI
import CoreLocation
import CoreWLAN
import IOBluetooth

final class RecognitionEnvironment: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = RecognitionEnvironment()
    private let manager = CLLocationManager()
    private var timer: Timer?
    private let rulesKey = "recognition.rules"
    @Published var rules = RecognitionRules() {
        didSet {
            guard rules != oldValue else { return }
            UserDefaults.standard.set(try? JSONEncoder().encode(rules), forKey: rulesKey)
            configureLocation()
            evaluate()
            updateTimer()
        }
    }
    @Published private(set) var denial: String? = "cond.checking"
    @Published private(set) var fix: CLLocation?
    @Published private(set) var network: String?
    @Published private(set) var devices: [String: String] = [:]
    var allowed: Bool { denial == nil }
    var changed: ((Bool) -> Void)?

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        if let data = UserDefaults.standard.data(forKey: rulesKey) {
            rules = (try? JSONDecoder().decode(RecognitionRules.self, from: data)) ?? RecognitionRules(enabled: false)
        }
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
        guard started, rules.enabled else { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.evaluate() }
        timer?.tolerance = 1
    }

    @objc private func woke() { fix = nil; evaluate() }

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
        let ssid = rules.enabled && rules.wifi && authorized ? CWWiFiClient.shared().interface()?.ssid() : nil
        if network != ssid { network = ssid }
        var distance: Double?
        if rules.location, authorized, let fix, abs(fix.timestamp.timeIntervalSinceNow) < 120,
           fix.horizontalAccuracy >= 0, let lat = rules.latitude, let lon = rules.longitude {
            distance = fix.distance(from: CLLocation(latitude: lat, longitude: lon)) + fix.horizontalAccuracy
        }
        var signal: Int?
        if rules.enabled && rules.phone {
            var names = [String: String]()
            for device in IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? [] {
                guard let address = device.addressString else { continue }
                names[address] = device.nameOrAddress
                if address == rules.address && device.isConnected() { signal = Int(device.rawRSSI()) }
            }
            if devices != names { devices = names }
        }
        let reason = rules.denial(network: network, distance: distance, signal: signal)
        let before = allowed
        if denial != reason { denial = reason }
        if before != allowed { changed?(allowed) }
    }
}

/// Access conditions, as sections of the settings Form.
struct RecognitionOptions: View {
    @ObservedObject var monitor = RecognitionEnvironment.shared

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
            Toggle(L("cond.enabled"), isOn: $monitor.rules.enabled)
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
                LabeledContent(L("cond.wifi.ssid")) {
                    HStack {
                        TextField(L("cond.wifi.ssid"), text: $monitor.rules.ssid)
                            .labelsHidden()
                            .frame(maxWidth: 200)
                        Button(L("cond.wifi.current")) { monitor.rules.ssid = monitor.network ?? "" }
                            .disabled(monitor.network == nil)
                    }
                }
            }
        }

        Section {
            Toggle(isOn: $monitor.rules.location) {
                SettingLabel(title: L("cond.location"), detail: L("cond.location.help"))
            }
            if monitor.rules.location {
                LabeledContent(L("cond.location.radius")) {
                    Stepper("\(Int(monitor.rules.radius)) m", value: $monitor.rules.radius, in: 50...5000, step: 50)
                        .monospacedDigit()
                }
                HStack {
                    Spacer()
                    Button(monitor.rules.latitude == nil ? L("cond.location.set") : L("cond.location.move")) {
                        guard let fix = monitor.fix else { return }
                        var rules = monitor.rules
                        rules.latitude = fix.coordinate.latitude
                        rules.longitude = fix.coordinate.longitude
                        monitor.rules = rules
                    }
                    .disabled(monitor.fix == nil)
                }
            }
        }

        Section {
            Toggle(isOn: $monitor.rules.phone) {
                SettingLabel(title: L("cond.phone"), detail: L("cond.phone.help"))
            }
            if monitor.rules.phone {
                Picker(L("cond.phone.device"), selection: $monitor.rules.address) {
                    Text(L("cond.phone.select")).tag("")
                    ForEach(monitor.devices.keys.sorted(), id: \.self) { key in Text(monitor.devices[key] ?? key).tag(key) }
                }
            }
        }
    }
}
