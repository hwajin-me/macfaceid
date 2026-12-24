import Foundation

/// Every feature of the app as Settings › Diagnostics lists it: what state it is in and what can be
/// done about it. Only facts go in, so the rules are tested without the app.
enum Feature: String, CaseIterable {
    // Recognition
    case engine, models, camera, backupCamera, faces, standby, notch, haptics
    // Where it signs in
    case sudo, touchID, reattach, admin, keychain, system, token, shape, path, lock
    // What it relies on
    case app, helper, safetyGuard, seal, accessibility, password, conditions, peers, cloud, updates, login

    enum Group: String, CaseIterable { case recognition, signIn, system }
    var group: Group {
        switch self {
        case .engine, .models, .camera, .backupCamera, .faces, .standby, .notch, .haptics: return .recognition
        case .sudo, .touchID, .reattach, .admin, .keychain, .system, .token, .shape, .path, .lock: return .signIn
        default: return .system
        }
    }
}

/// `off` is a choice, not a fault; `unavailable` cannot work on this Mac or in this build.
enum FeatureState: Equatable {
    case ok, off, unavailable, attention(String)
}

enum FeatureAction: Equatable {
    case install, reinstall, restart, seal
    /// A page of Settings, by name.
    case open(String)
}

struct FeatureFacts: Equatable {
    var allowed = true, engineAnswers = true, modelsPass = true
    var cameraGranted = true, cameraFound = true, backupSet = false, backupFound = false
    var enrolled = true, standby = false, hud = true, hudInstalled = true, hasNotch = true, haptics = true
    /// Installed, and the same file as in this version of the app.
    var sudo = false, sudoCurrent = true, sudoOff = false
    var touchID = false, touchIDSensor = true
    var reattachWanted = false, reattachApplied = false
    var admin = false, adminCurrent = true, adminOff = false, adminTogether = true
    var keychain = false, system = false
    var tokenAvailable = false, token = false
    var shape = false, path = false, trackpads = 1
    var lock = false, lockAccess = true
    var protected = true, helperEnabled = false, helperAnswers = false, safetyGuard = false
    var sealNeeded = false, sealed = true, sealOutdated = false
    var accessibility = true, password = true
    var conditionsUsed = false, peers = false, cloud = false, updates = true, login = false

    private var fillsPasswords: Bool { keychain || system || lock || (admin && adminTogether) }

    func state(_ feature: Feature) -> FeatureState {
        func on(_ value: Bool) -> FeatureState { value ? .ok : .off }
        switch feature {
        case .engine: return !allowed ? .off : engineAnswers ? .ok : .attention("feature.engine.silent")
        case .models: return modelsPass ? .ok : .attention("feature.models.failed")
        case .camera:
            return !cameraGranted ? .attention("diag.fix.camera") : cameraFound ? .ok : .attention("feature.camera.none")
        case .backupCamera: return !backupSet ? .off : backupFound ? .ok : .attention("camera.disconnected")
        case .faces: return enrolled ? .ok : .attention("diag.fix.face")
        case .standby: return on(standby)
        case .notch: return !hud ? .off : hudInstalled ? .ok : .attention("feature.file.missing")
        case .haptics: return !hasNotch ? .unavailable : on(haptics)
        case .sudo:
            return !sudo || sudoOff ? .off : !sudoCurrent ? .attention("feature.outdated") : gated()
        case .touchID: return touchID ? .ok : touchIDSensor ? .off : .unavailable
        case .reattach: return !reattachWanted ? .off : reattachApplied ? .ok : .attention("order.reattach.pending")
        case .admin:
            return !admin || adminOff ? .off : !adminCurrent ? .attention("feature.outdated") : gated()
        case .keychain: return keychain ? filling() : .off
        case .system: return system ? filling() : .off
        case .token: return token ? gated() : tokenAvailable ? .off : .unavailable
        case .shape, .path:
            return !(feature == .shape ? shape : path) ? .off
                : trackpads == 0 ? .attention("shape.state.unavailable") : gated()
        case .lock:
            return !lock ? .off : !lockAccess ? .attention("diag.fix.access")
                : !password ? .attention("diag.fix.password") : gated()
        case .app: return protected ? .ok : .attention("diag.fix.install")
        // Only registered once something needs it: the package installs without it.
        case .helper: return !helperEnabled ? .off : helperAnswers ? .ok : .attention("feature.helper.silent")
        case .safetyGuard: return safetyGuard ? .ok : sudo || admin ? .attention("feature.file.missing") : .off
        case .seal:
            return !sealNeeded ? .off : !sealed ? .attention("feature.seal.missing")
                : sealOutdated ? .attention("feature.seal.outdated") : .ok
        case .accessibility: return accessibility ? .ok : fillsPasswords ? .attention("diag.fix.access") : .off
        case .password: return password ? .ok : fillsPasswords ? .attention("diag.fix.password") : .off
        case .conditions: return !conditionsUsed ? .off : allowed ? .ok : .attention("prefs.blocked")
        case .peers: return on(peers)
        case .cloud: return on(cloud)
        case .updates: return on(updates)
        case .login: return on(login)
        }
    }

    /// Installed and current, but the engine refuses everything privileged for now.
    private func gated() -> FeatureState {
        !protected ? .attention("diag.fix.install") : sealNeeded && !sealed ? .attention("feature.seal.missing") : .ok
    }
    private func filling() -> FeatureState {
        !accessibility ? .attention("diag.fix.access") : !password ? .attention("diag.fix.password") : gated()
    }

    func action(_ feature: Feature) -> FeatureAction? {
        switch feature {
        case .engine: return allowed ? .restart : .open("conditions")
        case .models, .app: return state(feature) == .ok ? nil : .open("update")
        case .camera, .backupCamera, .faces: return .open("face")
        case .shape, .path: return .open("patterns")
        case .standby, .login: return .open("general")
        case .notch, .haptics: return state(feature) == .unavailable ? nil : .open("notch")
        // The first time goes through the guided setup, which also checks the camera and the face.
        case .sudo: return sudo ? .reinstall : .open("components")
        case .admin: return admin ? .reinstall : .install
        case .token: return token ? .reinstall : tokenAvailable ? .install : nil
        case .touchID: return state(.touchID) == .off ? .install : nil
        case .reattach: return .open("terminal")
        case .keychain, .system: return .open("security")
        case .lock, .accessibility, .password: return .open("session")
        case .helper: return helperEnabled ? .reinstall : .install
        case .safetyGuard: return sudo || admin ? .reinstall : nil
        case .seal: return sealNeeded ? .seal : nil
        case .conditions: return .open("conditions")
        case .peers: return .open("devices")
        case .cloud: return .open("cloud")
        case .updates: return .open("update")
        }
    }

    enum Part: Equatable { case sudoAndAdmin, sudo, admin, token }
    /// What a repair puts back: only parts that are there now, never something that was off. The
    /// guard comes with sudo or administrator prompts, and both of these need one confirmation.
    var installedParts: [Part] {
        (sudo && admin ? [.sudoAndAdmin] : sudo ? [.sudo] : admin ? [.admin] : []) + (token ? [.token] : [])
    }
    func parts(for feature: Feature) -> [Part] {
        switch feature {
        case .sudo: return [.sudo]
        case .admin: return [.admin]
        case .token: return [.token]
        case .safetyGuard: return Array(installedParts.filter { $0 != .token }.prefix(1))
        default: return []
        }
    }
}
