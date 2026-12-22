// SecuritySettings.swift — Settings › Security: the trade-offs between speed and safety, in one place.
import SwiftUI

struct SecurityOptions: View {
    @ObservedObject var settings = Settings.shared
    /// The smart card exists in this build or is paired.
    let token: Bool
    let apply: () -> Void

    var body: some View {
        Section {
            Toggle(isOn: $settings.dialogConfirm) {
                SettingLabel(title: L("security.confirm.title"), detail: L("security.confirm.desc"))
            }
            if settings.dialogKeychain {
                seconds(L("security.keychain.title"), L("security.keychain.desc"), $settings.keychainGrace)
            }
            if settings.dialogMode == "together" || settings.dialogKeychain {
                seconds(L("dialog.grace.title"), L("dialog.grace.desc"), $settings.dialogGrace)
            }
        } header: {
            Text(L("dialog.section"))
        }

        Section {
            Toggle(isOn: $settings.parallax.onChange(apply)) {
                SettingLabel(title: L("ui.lighting-and-head-turn-check"), detail: L("security.liveness.desc"))
            }
            Picker(selection: sealed(\.failures)) {
                ForEach([3, 5, 10], id: \.self) { Text(String(format: L("security.failures.count"), $0)).tag($0) }
                Text(L("security.failures.never")).tag(0)
            } label: {
                SettingLabel(title: L("security.failures.title"), detail: L("security.failures.desc"))
            }
            if settings.limits.failures > 0 {
                Picker(L("security.pause.title"), selection: sealed(\.pauseMinutes)) {
                    ForEach([1, 2, 5, 15], id: \.self) { Text(Self.duration($0 * 60)).tag($0) }
                }
            }
        } header: {
            Text(L("security.scans"))
        } footer: {
            Text(L("security.sealed"))
        }

        if token {
            Section {
                Picker(selection: sealed(\.tokenIdle)) {
                    ForEach([5, 10, 30], id: \.self) { Text(Self.duration($0)).tag($0) }
                } label: {
                    SettingLabel(title: L("security.token.idle.title"), detail: L("security.token.idle.desc"))
                }
                // With the check on everywhere the smart card has it already.
                Toggle(isOn: settings.parallax ? .constant(true) : sealed(\.tokenLiveness)) {
                    SettingLabel(title: L("security.token.liveness.title"), detail: L("security.token.liveness.desc"))
                }
                .disabled(settings.parallax)
            } header: {
                Text(L("token.title"))
            }
        }

        if settings.screenUnlockEnabled {
            Section {
                Toggle(isOn: $settings.scanOnLidOpen) {
                    SettingLabel(title: L("security.lid.title"), detail: L("security.lid.desc"))
                }
            } header: {
                Text(L("menu.capability.lock"))
            }
        }
    }

    /// Part of the root-owned seal: an administrator confirms once the changes settle.
    private func sealed<Value>(_ path: WritableKeyPath<SealLimits, Value>) -> Binding<Value> {
        Binding(get: { settings.limits[keyPath: path] }, set: {
            settings.limits[keyPath: path] = $0
            HelperManager.shared.scheduleSeal(threshold: settings.threshold)
        })
    }

    private func seconds(_ title: String, _ detail: String, _ value: Binding<Double>) -> some View {
        // A value from an older slider stays selectable.
        let choices = Set([0, 1, 2, 3, 5, 10] + [Int(value.wrappedValue)]).sorted()
        return Picker(selection: Binding(get: { Int(value.wrappedValue) }, set: { value.wrappedValue = Double($0) })) {
            ForEach(choices, id: \.self) { Text($0 == 0 ? L("security.wait.none") : Self.duration($0)).tag($0) }
        } label: {
            SettingLabel(title: title, detail: detail)
        }
    }

    private static func duration(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }
}
