import CoreGraphics
import Foundation

// Classification of SecurityAgent windows seen without an Accessibility tree.
var failures = 0
func check(_ ok: Bool, _ name: String) {
    print(ok ? "PASS \(name)" : "FAIL \(name)")
    if !ok { failures += 1 }
}

check(!DialogSignals.untouched(count: 2, originalKeys: 1, currentKeys: 1), "never added to existing input")
check(!DialogSignals.untouched(count: 0, originalKeys: 1, currentKeys: 2), "a key pressed since interrupts the write")
check(!DialogSignals.untouched(count: nil, originalKeys: 1, currentKeys: 1), "unknown field never filled")
check(DialogSignals.untouched(count: 0, originalKeys: 1, currentKeys: 1), "unchanged empty field")
check(!DialogSignals.canTypeAfterWrite(unsupported: false, initial: 0, current: 0, sameInput: true),
      "cleared or ambiguous AX write is not retried")
check(DialogSignals.canTypeAfterWrite(unsupported: true, initial: 0, current: 0, sameInput: true),
      "untouched unsupported field permits fallback")
check(!DialogSignals.canTypeAfterWrite(unsupported: true, initial: 2, current: 0, sameInput: true),
      "cleared partial entry is not retyped")
// Refills of a dialog kept on screen.
check(DialogSignals.mayRefill(refills: 0, noted: false, newText: false, untouchedFor: 4), "asks the same again")
check(!DialogSignals.mayRefill(refills: 0, noted: false, newText: false, untouchedFor: 2), "may still be checking")
check(!DialogSignals.mayRefill(refills: 0, noted: false, newText: false, untouchedFor: nil), "someone took over")
check(!DialogSignals.mayRefill(refills: 1, noted: false, newText: false, untouchedFor: 60), "the same text once")
check(DialogSignals.mayRefill(refills: 1, noted: true, newText: false, untouchedFor: nil), "a second new request")
check(!DialogSignals.mayRefill(refills: 2, noted: true, newText: true, untouchedFor: 60), "never more than two")
for (count, keys, target, allowed) in [(8 as Int?, UInt32(3), true, true), (0, 3, true, false),
    (7, 3, true, false), (8, 5, true, false), (8, 3, false, false), (nil, 3, true, false)] {
    check(DialogSignals.canConfirm(expected: 8, current: count, originalKeys: 3, currentKeys: keys,
                                   sameTarget: target) == allowed, "confirmation requires unchanged input and target")
}

for name in ["User Name:", "사용자 이름：", " Username ", "ユーザ名:"] {
    check(DialogSignals.isAccountLabel(name), "account label: \(name)")
}
for other in ["", "Password:", "PIN", "User Name: someone", "Account balance"] {
    check(!DialogSignals.isAccountLabel(other), "not an account label: \(other)")
}
for mask in 0..<32 {
    let allowed = DialogSignals.canFillKeychainAdmin(admin: mask & 1 != 0, keychain: mask & 2 != 0,
        focused: mask & 4 != 0, readablePassword: mask & 8 != 0, unchangedInput: mask & 16 != 0)
    check(allowed == (mask == 31), "keychain administrator delivery conditions \(mask)")
}

typealias Prompt = DialogSignals.PromptKind
for kind in [Prompt.keychain, .keychainAdmin] {
    check(kind.grace(touchID: false, delay: 0, keychainMinimum: 10) == 10, "minimum wait without Touch ID")
    check(kind.grace(touchID: true, delay: 2, keychainMinimum: 10) == 10, "minimum wait is preserved")
}
check(DialogSignals.knownEmpty(nil) == nil && DialogSignals.knownEmpty(-1) == nil, "unknown count retries")
check(DialogSignals.knownEmpty(0) == true && DialogSignals.knownEmpty(1) == false, "known entry state")
check(Prompt.keychainAdmin.supersedes(.admin, written: false), "late keychain label")
check(!Prompt.admin.supersedes(.keychainAdmin, written: false), "no downgrade")
check(DialogSignals.stillTyping(0.1) && !DialogSignals.stillTyping(0.5), "a match waits for a pause in the typing")
check(!Prompt.keychainAdmin.supersedes(.admin, written: true), "no rescan of filled prompt")
check(DialogSignals.pollInterval(hot: true, settled: true, scanning: false) == 0.5, "filled prompt slows down")
check(DialogSignals.pollInterval(hot: true, settled: false, scanning: true) == 0.12, "active scan stays responsive")
check(DialogSignals.pollInterval(hot: false, settled: false, scanning: false) == 1, "idle poll interval")

check(DialogSignals.focusedIndex([false, true, false]) == 1, "second of three windows owns focus")
check(DialogSignals.focusedIndex([false, false]) == nil, "another app has focus")
check(DialogSignals.focusedIndex([true, true]) == nil, "ambiguous focus")
let windowsByStep = [[true], [true, false], [false, true, false], [false, false], [false], [true], [], [true]]
let notices = windowsByStep.map {
    DialogSignals.ReviewNotice.notice(count: $0.count, hasUniqueFocus: DialogSignals.focusedIndex($0) != nil)
}
check(notices == [nil, .multiple(2), .multiple(3), .multiple(2), .needsAttention, nil, nil, nil],
      "review notices follow overlapping prompts and clear on focus or close")
check(DialogSignals.ReviewNotice.notice(count: 2, hasUniqueFocus: false) == .multiple(2),
      "no focus does not pick a prompt")
var work = DialogSignals.PendingScan()
let first = UUID(), secondApp = UUID(), resumed = UUID()
work.begin(first)
check(work.interrupt() == first, "interrupted scan is eligible for a fresh scan")
work.begin(secondApp)
check(!work.finish(first) && work.token == secondApp, "late A cannot consume B")
check(work.finish(secondApp) && work.interrupt() == nil, "never repeat an attempted input")
work.begin(resumed)
check(!work.finish(first) && work.finish(resumed) && !work.finish(resumed), "A resumes with a new scan once")
work.begin(first)
check(work.markMatched(first) && work.interrupt() == first, "focus interrupted after match before write")
work.begin(secondApp)
check(!work.markMatched(first) && work.markMatched(secondApp), "stale callback after rescheduling")
check(work.finish(secondApp) && work.interrupt() == nil, "action disarms retry even if outcome unknown")
check(DialogSignals.retryableScan("ERR camera-busy", attempt: 10), "wait for concurrent auth")
check(!DialogSignals.retryableScan(nil, attempt: 2), "exhaust transport retries")
for mask in 0..<64 {
    let accepted = DialogSignals.samePasswordTarget(sameWindow: mask & 1 != 0, sameField: mask & 2 != 0,
        focused: mask & 4 != 0, secure: mask & 8 != 0, pin: mask & 16 != 0, unchanged: mask & 32 != 0)
    check(accepted == (mask == 47), "same window, same password field, focus, no PIN or input: \(mask)")
}
for response in ["ERR busy", "ERR camera-busy", nil] {
    check(DialogSignals.retryableScan(response, attempt: 0) && !DialogSignals.retryableScan(response, attempt: 25),
          "bounded retry for interrupt")
}
for response in ["FAIL", "FAIL paused", "CANCEL", "OK", "ERR forbidden"] {
    check(!DialogSignals.retryableScan(response, attempt: 0), "no retry after decision: \(response)")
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
let pinWindow = DialogSignals.Window(id: 10, bounds: dialog.bounds, title: "Enter PIN for keychain")
check(verdict([pinWindow], hint: t0) == .unknown(10), "PIN beats admin hint and keychain label")
let titled = DialogSignals.Window(id: 8, bounds: dialog.bounds, title: "Keychain Access wants to use the login keychain")
check(verdict([titled], hint: nil) == .dialog(8, .keychain), "keychain title")
check(verdict([titled], seen: t0, hint: t0) == .dialog(8, .keychain), "keychain title wins over hint")
let second = DialogSignals.Window(id: 9, bounds: dialog.bounds, title: nil)
check(verdict([dialog, second], seen: t0, hint: t0) == .unknown(7), "two windows: never filled")
check(!DialogSignals.isDialogSized(.init(id: 1, bounds: CGRect(x: 0, y: 0, width: 40, height: 40), title: nil)), "tiny window ignored")
check(!DialogSignals.isDialogSized(.init(id: 1, bounds: CGRect(x: 0, y: 0, width: 3000, height: 2000), title: nil)), "full-screen window ignored")
check(DialogSignals.administratorMode(stored: nil, legacy: nil) == "together", "default with or without a card")
for mode in ["off", "face-first", "together"] {
    check(DialogSignals.administratorMode(stored: mode, legacy: false) == mode, "keep explicit mode: \(mode)")
}
check(DialogSignals.administratorMode(stored: nil, legacy: false) == "face-first", "legacy order")
let privacy = ["Privacy & Security is trying to unlock system settings.", "Touch ID or enter your PIN"]
for label in ["Use PIN…", "Use PIN...", "PIN 사용…", "PIN을 사용", "PINを使用"] {
    check(DialogSignals.pinChoiceIndex(labels: ["Cancel", label], messages: privacy, hasPasswordChoice: false) == 1,
          "PIN selector: \(label)")
}
for labels in [["Use Password…"], ["Cancel", "Verify PIN"], ["Use PIN", "Use PIN…"], ["Reset PIN"], []] {
    check(DialogSignals.pinChoiceIndex(labels: labels, messages: privacy, hasPasswordChoice: false) == nil,
          "reject ambiguous or unrelated PIN action")
}
check(DialogSignals.pinChoiceIndex(labels: ["Use PIN"], messages: privacy, hasPasswordChoice: true) == nil, "mixed methods")
check(DialogSignals.pinChoiceIndex(labels: ["Use PIN"], messages: [], hasPasswordChoice: false) == nil, "missing context")
check(Prompt.pinPanel.grace(touchID: true, delay: 0, keychainMinimum: 0) == 1, "Touch ID grace on PIN panel")
// The keychain dialog with a user name: a second request in the same window.
check(DialogSignals.mayRefillAccount(refills: 0, account: "", count: 0, untyped: true), "both fields emptied: ask again")
for (account, count) in [("jane", 0), ("", 3), ("jane", 3)] {
    check(!DialogSignals.mayRefillAccount(refills: 0, account: account, count: count, untyped: true), "kept name or password")
}
check(!DialogSignals.mayRefillAccount(refills: 0, account: nil, count: 0, untyped: true), "unreadable name")
check(!DialogSignals.mayRefillAccount(refills: 0, account: "", count: nil, untyped: true), "unreadable password")
check(!DialogSignals.mayRefillAccount(refills: 0, account: "", count: 0, untyped: false), "the user cleared it")
check(!DialogSignals.mayRefillAccount(refills: 2, account: "", count: 0, untyped: true), "capped")
// SecurityAgent's account sheet, as macOS 27 shows it for system extensions.
check(DialogSignals.pinConfirmIndex(["OK", "Cancel"]) == 0, "PIN sheet confirmation")
check(DialogSignals.pinConfirmIndex(["취소", "확인"]) == 1, "Korean PIN sheet confirmation")
for labels in [["Cancel"], ["OK", "OK"], ["Allow", "Cancel"], []] {
    check(DialogSignals.pinConfirmIndex(labels) == nil, "no single known confirmation")
}
let ours = "us.myong.mugshot.tokenhost.token:A", system = ["com.apple.setoken", "com.apple.ctkcard:user", "com.apple.setoken:aks"]
check(DialogSignals.onlyMugshotCard(system + [ours]), "Mugshot's card alone")
for tokens in [system, [], system + [ours, "com.apple.pivtoken:1"], ["com.apple.pivtoken:1"], [ours, "us.myong.mugshot.tokenhost.token:B"],
               ["us.myong.mugshot.tokenhost.tokenx:A"]] {
    check(!DialogSignals.onlyMugshotCard(tokens), "another or no card: \(tokens)")
}
func sheet(accounts: [String] = ["Jane Roe"], messages: [String] = ["Enter your PIN to continue"], count: Int? = 0,
           card: Bool = true, unchanged: Bool = true, confirm: Bool = true) -> Bool {
    DialogSignals.maySubmitAccountSheet(accounts: accounts, user: ["jane", "Jane Roe"], messages: messages, count: count,
                                        onlyMugshotCard: card, unchanged: unchanged, autoConfirm: confirm)
}
check(sheet(), "blank PIN sheet of this account")
for accounts in [["Other"], [], [""], ["Jane Roe", "Other"]] { check(!sheet(accounts: accounts), "account: \(accounts)") }
for count in [nil, 1, -1] as [Int?] { check(!sheet(count: count), "typed or unreadable PIN") }
check(!sheet(messages: ["Enter your password"]), "not a PIN sheet")
check(!sheet(card: false), "another card could take the PIN")
check(!sheet(unchanged: false), "keyboard elsewhere")
check(!sheet(confirm: false), "manual confirmation")
let mugshot = ["Mugshot Face ID", "Enter PIN"]
check(DialogSignals.mayRequestTokenMatch(labels: mugshot, count: 0, unchanged: true, autoConfirm: true), "identified blank token request")
for labels in [["Enter PIN"], ["Other Card", "PIN"], ["Mugshot Face ID"], ["Mugshot Face ID backup", "PIN"]] {
    check(!DialogSignals.mayRequestTokenMatch(labels: labels, count: 0, unchanged: true, autoConfirm: true), "identity required")
}
for count: Int? in [nil, 1] {
    check(!DialogSignals.mayRequestTokenMatch(labels: mugshot, count: count, unchanged: true, autoConfirm: true), "no unknown or typed PIN")
}
check(!DialogSignals.mayRequestTokenMatch(labels: mugshot, count: 0, unchanged: false, autoConfirm: true), "focus or input changed")
check(!DialogSignals.mayRequestTokenMatch(labels: mugshot, count: 0, unchanged: true, autoConfirm: false), "manual confirmation")
for text in ["Enter the PIN for the keychain", "키체인의 PIN을 입력하십시오.", "Voer de pincode in", "PIN-Code"] {
    check(DialogSignals.mentionsPIN(text), "smart card PIN: \(text)")
}
for text in ["Pinterest wants to use the login keychain", "typing the keychain password", "shipping"] {
    check(!DialogSignals.mentionsPIN(text), "not a PIN: \(text)")
}
print("dialog-signals: \(failures == 0 ? "ok" : "\(failures) failed")")
exit(failures == 0 ? 0 : 1)
