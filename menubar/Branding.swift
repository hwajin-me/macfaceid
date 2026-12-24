// Branding.swift — couleurs, logo, chemins, réglages persistants, exécution.
import SwiftUI
import AppKit
import AVFoundation
import Security

/// Texte localisé (Localizable.strings, repli anglais).
func L(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: nil)
}

enum Paths {
    static let bundleRes = Bundle.main.resourceURL

    /// Binaire autonome `faceid` s'il est embarqué → mode DISTRIBUÉ (bundle).
    static var faceidBinary: String? {
        guard let r = bundleRes else { return nil }
        let p = r.appendingPathComponent("faceid/faceid").path
        return FileManager.default.fileExists(atPath: p) ? p : nil
    }
    static var bundled: Bool { faceidBinary != nil }

    #if DEBUG
    // Mode DÉVELOPPEMENT : racine du projet (Info.plist ou fallback).
    static let root = Bundle.main.infoDictionary?["FaceIDProjectRoot"] as? String
        ?? FileManager.default.currentDirectoryPath
    #else
    // Une build de distribution ne cherche jamais de code hors de son bundle : ni le
    // dossier courant ni un chemin écrit dans l'Info.plist.
    static let root = Bundle.main.resourceURL?.path ?? Bundle.main.bundlePath
    #endif


    private static func res(_ s: String) -> String {
        bundleRes!.appendingPathComponent(s).path
    }
    static var helpersDir: String { bundled ? res("helpers") : "\(root)/helpers" }
    static var scriptsDir: String { bundled ? res("scripts") : "\(root)/scripts" }


    static func script(_ n: String) -> String { "\(scriptsDir)/\(n)" }
    /// Signed installer/manager CLI (replaces the former shell installers).
    static var mugshotctl: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/mugshotctl").path }
    static var supportDir: String {
        NSString(string: "~/Library/Application Support/faceid").expandingTildeInPath
    }

    /// Env passé aux process enfants ; ils trouvent leurs ressources depuis leur emplacement.
    ///
    /// `FACEID_LANG` transmet la localisation que macOS a retenue pour l'app : le
    /// moteur n'a pas de bundle et ne peut pas la résoudre lui-même, si bien qu'il
    /// affichait ses invites en français quelle que soit la langue du système.
    static var childEnv: [String: String] {
        ["FACEID_LANG": Bundle.main.preferredLocalizations.first ?? "en"]
    }
}

/// Caméras disponibles, dans l'ordre où le moteur les indexe.
enum Cameras {
    struct Device: Identifiable {
        let id: Int          // index passé au moteur via FACEID_CAMERA
        let name: String
        let uniqueID: String
        let isContinuity: Bool
    }

    /// The camera sealed for sudo, the lock screen and administrator prompts. Automatic seals none
    /// when a built-in camera exists (the engine then uses it). A Mac whose only camera is one
    /// external webcam (Mac mini, Studio) seals that one, otherwise privileged checks never get a
    /// camera and always fall back to the password. Automatic never lists Continuity devices, so it
    /// cannot wake a paired iPhone.
    static func sealedID(index: Int) -> String? {
        if index >= 0 { return list().first { $0.id == index }?.uniqueID }
        let devices = fixedDevices()
        if devices.contains(where: { $0.deviceType == .builtInWideAngleCamera }) { return nil }
        return devices.count == 1 ? devices[0].uniqueID : nil
    }
    /// Built-in and wired cameras only (no Continuity, no iPhone or iPad).
    static func fixedDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external],
                                         mediaType: .video, position: .unspecified).devices
            .filter { !$0.modelID.contains("iPhone") && !$0.modelID.contains("iPad") }
    }
    /// Automatic cannot pick for privileged checks: no built-in camera and several external ones.
    static func needsExplicitChoice(index: Int) -> Bool {
        guard index < 0 else { return false }
        let devices = fixedDevices()
        return !devices.contains(where: { $0.deviceType == .builtInWideAngleCamera }) && devices.count > 1
    }

    /// Same enumeration as the engine camera (engine/Vision/Camera.swift), so indexes match.
    static func list() -> [Device] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) { types.append(.continuityCamera) }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .unspecified)
        return session.devices.enumerated().map { index, device in
            var continuity = device.modelID.contains("iPhone") || device.modelID.contains("iPad")
            if #available(macOS 14.0, *), device.deviceType == .continuityCamera { continuity = true }
            return Device(id: index, name: device.localizedName, uniqueID: device.uniqueID, isContinuity: continuity)
        }
    }
}

enum Brand {
    static let green = Color(red: 0.525, green: 0.910, blue: 0.541)
    static let greenNS = NSColor(red: 0.525, green: 0.910, blue: 0.541, alpha: 1)
    // Surfaces and accents resolve per appearance so semantic (.primary/.secondary)
    // text keeps its contrast in both Light and Dark mode.
    static let statusGreen = adaptive(light: NSColor(red: 0.10, green: 0.40, blue: 0.20, alpha: 1),
                                      dark: greenNS)
    static let paper = adaptive(light: NSColor(red: 0.982, green: 0.985, blue: 0.983, alpha: 1),
                                dark: NSColor(red: 0.085, green: 0.095, blue: 0.09, alpha: 1))
    static let paperTop = adaptive(light: .white,
                                   dark: NSColor(red: 0.13, green: 0.145, blue: 0.137, alpha: 1))
    static let mint = adaptive(light: NSColor(red: 0.92, green: 0.968, blue: 0.939, alpha: 1),
                               dark: NSColor(red: 0.16, green: 0.25, blue: 0.19, alpha: 1))
    static let mist = adaptive(light: NSColor(red: 0.87, green: 0.95, blue: 0.92, alpha: 0.48),
                               dark: NSColor(red: 0.20, green: 0.36, blue: 0.27, alpha: 0.30))

    static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }

    /// The one main button of a page: dark green with white text on light surfaces, pale mint with
    /// dark text on dark ones.
    static let actionInk = adaptive(light: .white, dark: NSColor(red: 0.06, green: 0.06, blue: 0.07, alpha: 1))
    /// Dark enough for the white label the glass button uses, in both modes.
    static let glassTint = adaptive(light: NSColor(red: 0.12, green: 0.45, blue: 0.24, alpha: 1),
                                    dark: NSColor(red: 0.14, green: 0.48, blue: 0.26, alpha: 1))
    static var actionFill: LinearGradient {
        LinearGradient(colors: [
            adaptive(light: NSColor(red: 0.13, green: 0.46, blue: 0.25, alpha: 1),
                     dark: NSColor(red: 0.88, green: 0.95, blue: 0.89, alpha: 1)),
            adaptive(light: NSColor(red: 0.10, green: 0.40, blue: 0.20, alpha: 1),
                     dark: NSColor(red: 0.81, green: 0.91, blue: 0.83, alpha: 1))
        ], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    static var surface: some View {
        ZStack {
            LinearGradient(colors: [paperTop, paper], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [mint, mint.opacity(0)], center: .init(x: 0.38, y: 0.03),
                           startRadius: 10, endRadius: 305)
            RadialGradient(colors: [mist, .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 260)
            if let grain {
                Image(decorative: grain, scale: 2)
                    .resizable(resizingMode: .tile)
                    .interpolation(.none)
                    .blendMode(.softLight)
                    .opacity(0.09)
            }
        }
        .compositingGroup()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    // One cached tile, independent of the window size and its animation frames.
    private static let grain: CGImage? = {
        let side = 256
        var state: UInt64 = 1717
        let pixels = (0..<(side * side)).map { _ in
            state = state &* 2_862_933_555_777_941_757 &+ 3_037_000_493
            return UInt8(truncatingIfNeeded: state >> 32)
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()
}

struct MugshotPrimaryButton: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Brand.actionInk)
            .padding(.horizontal, 16)
            .frame(minHeight: 31)
            .padding(.vertical, 2)
            .background(Brand.actionFill, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Brand.statusGreen.opacity(configuration.isPressed ? 0.22 : 0.09))
                    .allowsHitTesting(false)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.23, dampingFraction: 0.72),
                       value: configuration.isPressed)
    }
}

extension View {
    /// The one main button of a page or sheet: Liquid Glass where the system has it.
    @ViewBuilder func mugshotPrimary() -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            buttonStyle(.glassProminent).controlSize(.large).tint(Brand.glassTint)
        } else {
            buttonStyle(MugshotPrimaryButton())
        }
        #else
        buttonStyle(MugshotPrimaryButton())
        #endif
    }
    /// Sheets bring their own glass since macOS 26; before, the brand surface.
    @ViewBuilder func mugshotSheet() -> some View {
        if #available(macOS 26.0, *) { self } else { background(Brand.surface.ignoresSafeArea()) }
    }
}

/// Réglages persistés (UserDefaults) et poussés au daemon via l'environnement.
final class Settings: ObservableObject {
    static let shared = Settings()
    private let d = UserDefaults.standard

    /// Stored dialog order; a 1.4.3 pre-release toggle set to off carries over.
    static var dialogModeStored: String {
        let d = UserDefaults.standard
        return DialogSignals.administratorMode(stored: d.string(forKey: "faceid.dialogMode"),
                                               legacy: d.object(forKey: "faceid.dialogAdmin") as? Bool)
    }

    @Published var faceWait: Double { didSet { d.set(faceWait, forKey: "faceid.faceWait") } }
    @Published var lockWait: Double { didSet { d.set(lockWait, forKey: "faceid.lockWait") } }
    @Published var timeout: Double { didSet { d.set(timeout, forKey: "faceid.timeout") } }
    @Published var threshold: Double { didSet { d.set(threshold, forKey: "faceid.threshold") } }
    // Off by default, as Face ID: a frontal face authenticates at once and the head turn is asked
    // when something looks wrong (SealLimits.stepUp). On: every scan asks for it.
    @Published var parallax = UserDefaults.standard.object(forKey: "faceid.parallax") as? Bool ?? false {
        didSet { d.set(parallax, forKey: "faceid.parallax") }
    }
    // No longer shown or sent to the engine: Face ID now replaces the password prompt
    // without a chooser. Kept only because Preferences-v1.json (iCloud Drive) requires the
    // field, so older Mugshot versions on other Macs can still decode it.
    @Published var modal: Bool { didSet { d.set(modal, forKey: "faceid.modal") } }
    // Neither shown nor sent any more: SealLimits.attention applies to every scan. Kept, like
    // `modal`, for the preferences file shared with older versions.
    @Published var gaze: Bool { didSet { d.set(gaze, forKey: "faceid.gaze") } }
    /// Keep looks from clear matches (engine/Logic/Robustness.swift).
    @Published var adaptive: Bool { didSet { d.set(adaptive, forKey: "faceid.adaptive") } }
    /// Keep the outcome of the last scans (engine/Logic/ScanHistory.swift).
    @Published var history: Bool { didSet { d.set(history, forKey: "faceid.history") } }
    /// How long scans and pictures are kept (engine/Core/Config.swift).
    static let historyChoices = [1, 7, 30, 60, 90], photoFormats = ["heic", "jpg", "webp"]
    @Published var historyDays: Int { didSet { d.set(historyDays, forKey: "faceid.historyDays") } }
    /// A picture of every successful authentication. Off until asked for: it shows whoever is there.
    @Published var photos: Bool { didSet { d.set(photos, forKey: "faceid.photos") } }
    @Published var photoFormat: String { didSet { d.set(photoFormat, forKey: "faceid.photoFormat") } }
    @Published var hud: Bool { didSet { d.set(hud, forKey: "faceid.hud") } }
    @Published var screenUnlockEnabled: Bool {
        didSet { d.set(screenUnlockEnabled, forKey: "faceid.screenUnlock") }
    }
    @Published var scanOnHover: Bool { didSet { d.set(scanOnHover, forKey: "faceid.scanOnHover") } }
    @Published var scanOnLockInput: Bool { didSet { d.set(scanOnLockInput, forKey: "faceid.scanOnLockInput") } }
    /// Face ID inside Apple's administrator and login-keychain dialogs (SecurityDialogFace).
    /// Administrator and other authorization dialogs: "together" (Face ID while the dialog is open),
    /// "face-first" (scan before the dialog) or "off".
    @Published var dialogMode: String {
        didSet { d.set(dialogMode, forKey: "faceid.dialogMode") }
    }
    /// sudo: "together", "face-first", "touchid-first" or "off".
    @Published var sudoMode: String { didSet { d.set(sudoMode, forKey: "faceid.sudoMode") } }
    @Published var dialogKeychain: Bool { didSet { d.set(dialogKeychain, forKey: "faceid.dialogKeychain"); limits.skipKeychain = !dialogKeychain } }
    /// Seconds left to Touch ID and typing before Face ID fills a dialog (0: at once).
    @Published var dialogGrace: Double { didSet { d.set(dialogGrace, forKey: "faceid.dialogGrace") } }
    /// Fill (never submit) the password field of Apple's other system prompts on a match.
    @Published var autofillSystem: Bool { didSet { d.set(autofillSystem, forKey: "faceid.autofillSystem"); limits.skipSystem = !autofillSystem } }
    /// Fill administrator and keychain dialogs, but leave Return to the user.
    @Published var dialogConfirm: Bool { didSet { d.set(dialogConfirm, forKey: "faceid.dialogConfirm"); limits.confirmDialogs = dialogConfirm } }
    /// Seconds a keychain dialog stays readable before it is filled (0: at once).
    @Published var keychainGrace: Double { didSet {
        d.set(keychainGrace, forKey: "faceid.keychainGrace")
        limits.keychainWait = Self.keychainWait(keychainGrace)
    } }
    /// Scan by itself when the lid opens on a locked screen.
    @Published var scanOnLidOpen: Bool { didSet { d.set(scanOnLidOpen, forKey: "faceid.scanOnLidOpen") } }
    /// Sealed for the engine (HelperManager): these are only the wanted values.
    @Published var limits: SealLimits { didSet { d.set(limits.withoutShape.dictionary, forKey: "faceid.limits") } }
    @Published var lockScreenShortcut: LockScreenShortcut {
        didSet { d.set(try? JSONEncoder().encode(lockScreenShortcut), forKey: "faceid.lockScreenShortcut") }
    }
    @Published var lockHUDDisplay: String { didSet { d.set(lockHUDDisplay, forKey: "faceid.lockHUDDisplay") } }
    @Published var standby = CameraStandby.load() {
        didSet {
            d.set(try? JSONEncoder().encode(standby), forKey: "faceid.cameraStandby")
            RecognitionEnvironment.shared.standbyChanged()
        }
    }
    @Published var backupCameraID = UserDefaults.standard.string(forKey: "faceid.backupCameraID") ?? "" {
        didSet { d.set(backupCameraID, forKey: "faceid.backupCameraID") }
    }
    @Published var primaryCameraID = UserDefaults.standard.string(forKey: "faceid.primaryCameraID") {
        didSet { d.set(primaryCameraID, forKey: "faceid.primaryCameraID") }
    }
    var sealedPrimaryCamera: String? {
        if let primaryCameraID, !primaryCameraID.isEmpty { return primaryCameraID }
        return Cameras.sealedID(index: primaryCameraID == nil ? cameraIndex : -1)
    }
    @Published var cameraIndex: Int { didSet { d.set(cameraIndex, forKey: "faceid.camera") } }

    private static func grace(_ seconds: Double) -> Double { seconds.isFinite ? min(10, max(0, seconds)) : 0 }
    private static func keychainWait(_ seconds: Double) -> Int {
        seconds.isFinite ? Int(min(max(seconds, 0), Double(SealLimits.keychainRange.upperBound))) : 0
    }
    private init() {
        let wait = d.object(forKey: "faceid.faceWait") as? Double ?? 5
        faceWait = wait.isFinite ? min(8, max(2.5, wait)) : 5
        let lock = d.object(forKey: "faceid.lockWait") as? Double ?? 6
        lockWait = lock.isFinite ? min(6, max(4.5, lock)) : 6
        let savedTimeout = d.object(forKey: "faceid.timeout") as? Double ?? 8
        timeout = savedTimeout.isFinite ? min(15, max(3, savedTimeout)) : 8
        let bar = d.object(forKey: "faceid.threshold") as? Double ?? 0.36
        threshold = bar.isFinite ? min(0.9, max(0.30, bar)) : 0.36
        modal = d.object(forKey: "faceid.modal") as? Bool ?? true
        gaze = d.bool(forKey: "faceid.gaze")
        adaptive = d.object(forKey: "faceid.adaptive") as? Bool ?? true
        history = d.object(forKey: "faceid.history") as? Bool ?? true
        let days = d.integer(forKey: "faceid.historyDays")
        historyDays = Self.historyChoices.contains(days) ? days : 30
        photos = d.bool(forKey: "faceid.photos")
        photoFormat = d.string(forKey: "faceid.photoFormat").flatMap { Self.photoFormats.contains($0) ? $0 : nil } ?? "heic"
        hud = d.object(forKey: "faceid.hud") as? Bool ?? true
        screenUnlockEnabled = d.object(forKey: "faceid.screenUnlock") as? Bool ?? false
        scanOnHover = d.object(forKey: "faceid.scanOnHover") as? Bool ?? false
        scanOnLockInput = d.bool(forKey: "faceid.scanOnLockInput")
        dialogMode = Self.dialogModeStored
        sudoMode = d.string(forKey: "faceid.sudoMode") ?? "together"
        dialogKeychain = d.object(forKey: "faceid.dialogKeychain") as? Bool ?? true
        dialogGrace = Self.grace(d.double(forKey: "faceid.dialogGrace"))
        autofillSystem = d.object(forKey: "faceid.autofillSystem") as? Bool ?? true
        dialogConfirm = d.bool(forKey: "faceid.dialogConfirm")
        keychainGrace = Self.grace(d.double(forKey: "faceid.keychainGrace"))
        scanOnLidOpen = d.object(forKey: "faceid.scanOnLidOpen") as? Bool ?? true
        var wanted = SealLimits(d.dictionary(forKey: "faceid.limits")) ?? SealLimits()
        // Never from the preferences, which any program can write: only what was confirmed.
        wanted.patterns = HelperManager.sealedLimits.patterns
        wanted.skipKeychain = !(d.object(forKey: "faceid.dialogKeychain") as? Bool ?? true)
        wanted.skipSystem = !(d.object(forKey: "faceid.autofillSystem") as? Bool ?? true)
        wanted.confirmDialogs = d.bool(forKey: "faceid.dialogConfirm")
        wanted.keychainWait = Self.keychainWait(d.double(forKey: "faceid.keychainGrace"))
        limits = wanted
        lockScreenShortcut = d.data(forKey: "faceid.lockScreenShortcut")
            .flatMap { try? JSONDecoder().decode(LockScreenShortcut.self, from: $0) } ?? .defaultShortcut
        lockHUDDisplay = d.string(forKey: "faceid.lockHUDDisplay") ?? FusionDisplay.automatic
        cameraIndex = d.object(forKey: "faceid.camera") as? Int ?? -1
    }

    var env: [String: String] {
        var e = ["FACEID_TIMEOUT": String(timeout),
                 "FACEID_NO_FACE_ABORT": String(faceWait),
                 "FACEID_LOCK_TIMEOUT": String(lockWait),
                 "FACEID_THRESHOLD": String(format: "%.2f", threshold),
                 "FACEID_ADAPTIVE": adaptive ? "1" : "0",
                 "FACEID_HISTORY": history ? "1" : "0",
                 "FACEID_HISTORY_DAYS": String(historyDays),
                 "FACEID_PHOTOS": photos ? "1" : "0",
                 "FACEID_PHOTO_FORMAT": photoFormat,
                 "FACEID_PARALLAX": parallax ? "1" : "0",
                 "FACEID_CAMERA_STANDBY": RecognitionEnvironment.shared.standbyValue,
                 "FACEID_HUD": hud ? "1" : "0",
                 FusionDisplay.preferenceKey: lockHUDDisplay]
        if let primaryCameraID, !primaryCameraID.isEmpty { e["FACEID_CAMERA_ID"] = primaryCameraID }
        if primaryCameraID == nil && cameraIndex >= 0 { e["FACEID_CAMERA"] = String(cameraIndex) }
        if !backupCameraID.isEmpty { e["FACEID_BACKUP_CAMERA_ID"] = backupCameraID }
        // The app scans administrator dialogs itself: the plug-in's sequential scan steps aside.
        if SecurityDialogFace.adminActive { e["FACEID_DIALOG_FACE"] = "1" }
        e["FACEID_DIALOG_MODE"] = dialogMode
        e["FACEID_SUDO_MODE"] = sudoMode
        return e
    }
}

enum Status {
    static var enrolled: Bool {
        FileManager.default.fileExists(atPath: "\(Paths.supportDir)/embeddings.npy")
    }
    static var sudoOrder: PAMConfig.SudoOrder {
        PAMConfig.sudoOrder((try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8)) ?? "")
    }
    static var sudoActive: Bool {
        guard let s = try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8)
        else { return false }
        return s.contains("pam_faceid")
    }
    /// Administrator prompts routed through the Face ID plug-in (read-only check).
    static var adminActive: Bool {
        var raw: CFDictionary?
        guard AuthorizationRightGet("system.privilege.admin", &raw) == errAuthorizationSuccess,
              let rule = (raw as? [String: Any])?["rule"] else { return false }
        let face = "us.myong.mugshot.authorization.face"
        return (rule as? [String])?.contains(face) == true || rule as? String == face
    }
    /// The root safety guard is installed whenever a component is.
    /// This build has the token extension (it needs a provisioning profile).
    static var tokenAvailable: Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundlePath
            + "/Contents/Library/MugshotTokenHost.app/Contents/embedded.provisionprofile")
    }
    /// The token is paired with this account (installer/TokenPairing.swift keeps the record).
    static var tokenActive: Bool {
        (NSDictionary(contentsOfFile: "/Library/Application Support/Mugshot/token.plist") as? [String: [String]])?[NSUserName()] != nil
    }
    static var guardActive: Bool {
        FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/us.myong.mugshot.guard.plist")
    }
}

/// Même règle que `Paths.isProtectedInstall` du moteur : sudo, l'écran verrouillé et les
/// invites administrateur ne font confiance qu'à un bundle dont le code et les
/// ressources appartiennent à root et ne sont modifiables par personne d'autre.
/// Une copie glissée depuis l'image disque appartient à l'utilisateur : le moteur y
/// répond alors « ERR untrusted-install » à toute vérification privilégiée.
enum InstallIntegrity {
    static func isProtected(bundle: URL = Bundle.main.bundleURL) -> Bool {
        // Le moteur part de son exécutable résolu ; on suit le même chemin.
        let app = bundle.standardizedFileURL.resolvingSymlinksInPath()
        let contents = app.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        let engine = resources.appendingPathComponent("faceid/faceid")
        let trees = ["helpers", "models", "i18n"].map { resources.appendingPathComponent($0) }
        func protected(_ path: String) -> Bool {
            var s = stat()
            return lstat(path, &s) == 0 && s.st_uid == 0 && s.st_mode & 0o022 == 0
                && s.st_mode & S_IFMT != S_IFLNK
        }
        let required = [app, contents, resources, engine.deletingLastPathComponent(), engine] + trees
        guard required.allSatisfy({ protected($0.path) }) else { return false }
        for tree in trees {
            var failed = false
            guard let entries = FileManager.default.enumerator(
                at: tree, includingPropertiesForKeys: nil, options: [],
                errorHandler: { _, _ in failed = true; return false }) else { return false }
            for case let entry as URL in entries where !protected(entry.path) { return false }
            if failed { return false }
        }
        return true
    }
}

enum Run {
    /// (exécutable, arguments) pour une sous-commande faceid, selon le mode.
    static func faceidCmd(_ sub: [String]) -> (String, [String]) {
        #if DEBUG
        (Paths.faceidBinary ?? Paths.root + "/build/faceid", sub)
        #else
        (Paths.faceidBinary ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/faceid/faceid").path, sub)
        #endif
    }

    /// Lance une sous-commande faceid en bloquant, retourne (code, sortie).
    @discardableResult
    static func faceid(_ sub: [String], env: [String: String] = [:]) -> (code: Int32, out: String) {
        let (exe, args) = faceidCmd(sub)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        e.merge(Paths.childEnv) { _, n in n }
        e.merge(env) { _, n in n }
        p.environment = e
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        // Read first: a child with more to say than the pipe holds would wait for ever, and so would this.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func bashUser(_ command: String) -> (code: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-lc", command]
        if !Paths.bundled { p.currentDirectoryURL = URL(fileURLWithPath: Paths.root) }
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        // Read first: a child with more to say than the pipe holds would wait for ever, and so would this.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
