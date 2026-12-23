import CoreGraphics
import Foundation

// Classification of SecurityAgent windows seen without an Accessibility tree.
var failures = 0
func check(_ ok: Bool, _ name: String) {
    print(ok ? "PASS \(name)" : "FAIL \(name)")
    if !ok { failures += 1 }
}

check(!DialogSignals.canTypeAfterWrite(unsupported: false, initial: 0, current: 0, sameInput: true),
      "cleared or ambiguous AX write is not retried")
check(DialogSignals.canTypeAfterWrite(unsupported: true, initial: 0, current: 0, sameInput: true),
      "untouched unsupported field permits fallback")
check(!DialogSignals.canTypeAfterWrite(unsupported: true, initial: 2, current: 0, sameInput: true),
      "cleared partial entry is not retyped")
for (count, keys, target, allowed) in [(8 as Int?, UInt32(3), true, true), (0, 3, true, false),
    (7, 3, true, false), (8, 5, true, false), (8, 3, false, false), (nil, 3, true, false)] {
    check(DialogSignals.canConfirm(expected: 8, current: count, originalKeys: 3, currentKeys: keys,
                                   sameTarget: target) == allowed, "confirmation requires unchanged input and target")
}

let t0 = Date(timeIntervalSince1970: 1_000_000)
let dialog = DialogSignals.Window(id: 7, bounds: CGRect(x: 0, y: 0, width: 440, height: 300), title: nil)
let keychainWords = { (s: String) in s.lowercased().contains("keychain") }
func verdict(_ windows: [DialogSignals.Window], seen: Date = t0, hint: Date?) -> DialogSignals.Verdict {
    DialogSignals.classify(windows: windows, firstSeen: { _ in seen }, authorizationHint: hint, mentionsKeychain: keychainWords)
}

check(verdict([], hint: t0) == .none, "no window")
check(verdict([dialog], hint: nil) == .unknown(7), "window without hint stays unknown")
check(verdict([dialog], seen: t0.addingTimeInterval(0.4), hint: t0) == .dialog(7, .admin), "fresh hint: administrator")
check(verdict([dialog], seen: t0.addingTimeInterval(-0.1), hint: t0) == .dialog(7, .admin), "pipe jitter tolerated")
check(verdict([dialog], seen: t0.addingTimeInterval(-0.5), hint: t0) == .unknown(7), "window already there before the hint")
check(verdict([dialog], seen: t0.addingTimeInterval(3), hint: t0) == .unknown(7), "window long after the hint")
check(verdict([dialog], seen: t0.addingTimeInterval(30), hint: t0) == .unknown(7), "old hint ignored")
check(verdict([dialog], seen: t0.addingTimeInterval(-5), hint: t0) == .unknown(7), "window older than hint ignored")
let titled = DialogSignals.Window(id: 8, bounds: dialog.bounds, title: "Keychain Access wants to use the login keychain")
check(verdict([titled], hint: nil) == .dialog(8, .keychain), "keychain title")
check(verdict([titled], seen: t0, hint: t0) == .dialog(8, .keychain), "keychain title wins over hint")
let second = DialogSignals.Window(id: 9, bounds: dialog.bounds, title: nil)
check(verdict([dialog, second], seen: t0, hint: t0) == .unknown(7), "two windows: never filled")
check(!DialogSignals.isDialogSized(.init(id: 1, bounds: CGRect(x: 0, y: 0, width: 40, height: 40), title: nil)), "tiny window ignored")
check(!DialogSignals.isDialogSized(.init(id: 1, bounds: CGRect(x: 0, y: 0, width: 3000, height: 2000), title: nil)), "full-screen window ignored")
for text in ["Enter the PIN for the keychain", "키체인의 PIN을 입력하십시오.", "Voer de pincode in", "PIN-Code"] {
    check(DialogSignals.mentionsPIN(text), "smart card PIN: \(text)")
}
for text in ["Pinterest wants to use the login keychain", "typing the keychain password", "shipping"] {
    check(!DialogSignals.mentionsPIN(text), "not a PIN: \(text)")
}
print("dialog-signals: \(failures == 0 ? "ok" : "\(failures) failed")")
exit(failures == 0 ? 0 : 1)
