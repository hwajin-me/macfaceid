// SecuritySettings.swift — Settings › Security: password dialogs, the smart card and the lid. Scans are under Face.
import SwiftUI

struct SecurityOptions: View {
    @ObservedObject var settings = Settings.shared
    /// The smart card exists in this build or is paired.
    let token: Bool

    /// Sealed as well (SealLimits), so nothing running as the user can switch them off.
    private func seal() { HelperManager.shared.scheduleSeal(threshold: settings.threshold) }

    var body: some View {
        Section {
            Toggle(isOn: $settings.dialogConfirm.onChange(seal)) {
                SettingLabel(title: L("security.confirm.title"), detail: L("security.confirm.desc"))
            }
            if settings.dialogKeychain {
                seconds(L("security.keychain.title"), L("security.keychain.desc"), $settings.keychainGrace.onChange(seal))
            }
            if settings.dialogMode == "together" || settings.dialogKeychain {
                seconds(L("dialog.grace.title"), L("dialog.grace.desc"), $settings.dialogGrace)
            }
        } header: {
            Text(L("dialog.section"))
        }

        if token {
            Section {
                Picker(selection: settings.sealed(\.tokenIdle)) {
                    ForEach([5, 10, 30], id: \.self) { Text(Self.duration($0)).tag($0) }
                } label: {
                    SettingLabel(title: L("security.token.idle.title"), detail: L("security.token.idle.desc"))
                }
                // With the check on everywhere the smart card has it already.
                let covered = settings.parallax || settings.limits.adminTurn
                Toggle(isOn: covered ? .constant(true) : settings.sealed(\.tokenLiveness)) {
                    SettingLabel(title: L("security.token.liveness.title"), detail: L("security.token.liveness.desc"))
                }
                .disabled(covered)
            } header: {
                Text(L("token.title"))
            } footer: {
                Text(L("face.sealed"))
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

    private func seconds(_ title: String, _ detail: String, _ value: Binding<Double>) -> some View {
        // A value from an older slider stays selectable.
        let choices = Set([0, 1, 2, 3, 5, 10] + [Int(value.wrappedValue)]).sorted()
        return Picker(selection: Binding(get: { Int(value.wrappedValue) }, set: { value.wrappedValue = Double($0) })) {
            ForEach(choices, id: \.self) { Text($0 == 0 ? L("security.wait.none") : Self.duration($0)).tag($0) }
        } label: {
            SettingLabel(title: title, detail: detail)
        }
    }

    static func duration(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
    }
}
