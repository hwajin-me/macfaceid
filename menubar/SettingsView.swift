// SettingsView.swift — la fenêtre principale de Mugshot.
//
// C'est ce que voit l'utilisateur quand il ouvre l'app. Elle commence par répondre à la
// question « est-ce que ça marche ? » et donne accès aux réglages de chaque fonction.
import SwiftUI
import AVFoundation
import Sparkle
import Carbon.HIToolbox

struct SettingsView: View {
    static let size = CGSize(width: 860, height: 660)
    static let minimum = CGSize(width: 760, height: 520)

    @ObservedObject var settings = Settings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var setup = SetupFlow()
    @StateObject private var lockSetup = LockScreenSetupFlow()
    var onEnroll: (_ appending: Bool) -> Void
    var onApply: () -> Void          // redémarre le daemon avec le nouvel env

    @AppStorage("faceid.showDock") private var showDock = false
    @AppStorage("faceid.showMenuBar") private var showMenuBar = true
    @AppStorage("faceid.notchGlowColor") private var glowColor = ""
    @AppStorage("faceid.notchBorderColor") private var borderColor = ""
    @AppStorage("faceid.notchGlowRadius") private var glowRadius = 16.0

    @AppStorage("faceid.notchGlowBrightness") private var glowBrightness = 0.85
    @AppStorage("faceid.adminRestoreFocusAfterClick") private var adminRestoreFocusAfterClick = false
    @AppStorage("faceid.notchSize") private var notchSize = "standard"
    @AppStorage("faceid.notchMotion") private var notchMotion = "smooth"
    @State private var previewState = "scan"
    @State private var hudLabels = HUDText.read(.standard)
    @AppStorage("faceid.warningStyle") private var warningStyle = "outline"
    @AppStorage("faceid.errorStyle") private var errorStyle = "glow"
    @AppStorage("faceid.successStyle") private var successStyle = "standard"
    @AppStorage("faceid.warningMotion") private var warningMotion = "pulse"
    @AppStorage("faceid.errorMotion") private var errorMotion = "shake"
    @AppStorage("faceid.successMotion") private var successMotion = "bounce"
    @AppStorage("faceid.notchSpeed") private var notchSpeed = 1.0
    @AppStorage(NotchHaptics.key) private var notchHaptics = true
    @AppStorage("faceid.notchIcon") private var notchIcon = "theme"
    @AppStorage("faceid.notchStyle") private var notchStyle = "fusion"
    @State private var preview: Process?
    @State private var previewError = ""
    private var sudoActive: Bool { sudoOrder.installed }
    @State private var sudoOrder = Status.sudoOrder
    @State private var enrolled = Status.enrolled
    @State private var busy = false
    @State private var adminActive = Status.adminActive
    @State private var guardActive = Status.guardActive
    @State private var componentBusy: Int?
    @State private var note = ""
    @State private var showingSetup = false
    @State private var showingLockSetup = false
    @State private var testResult: TestResult?
    @State private var isTesting = false
    @State private var loginEnabled = false
    @AppStorage("faceid.menuIcon") private var menuIcon = "default"
    @State private var accessibilityTrusted = LockScreenAccessibility.isTrusted
    @State private var hasPassword = false
    // Root-owned bundle (installer package): the engine refuses privileged checks otherwise.
    @State private var protectedInstall = InstallIntegrity.isProtected()
    // `mugshotctl status`: the PAM module or authorization plugin installed in /usr/local and
    // /Library no longer match this app's copies (typically after a Sparkle update).
    @State private var componentsStale = false
    @State private var checkingComponents = false
    @State private var pendingComponentCheck = false
    @State private var componentGeneration = UUID()
    @State private var tokenActive = false
    @State private var page: Page? = .overview
    @State private var settingsSearch = ""
    @ObservedObject private var sync = PreferenceSync.shared
    // Listé une fois : brancher un iPhone pendant que la fenêtre est ouverte est rare,
    // et ré-interroger AVFoundation à chaque rendu réveillerait le téléphone.
    /// Asked once: SwiftUI evaluates a default each time it creates this view.
    private static let firstCameras = Cameras.list()
    @State private var cameras = SettingsView.firstCameras
    @State private var sweeps = 0
    @State private var fusionDisplays = FusionDisplay.available()
    @State private var hasNotch = !NotchHaptics.connectedNotches().isEmpty

    struct TestResult { let ok: Bool; let detail: String; var failure: String? = nil }

    private enum Page: String, Hashable, CaseIterable {
        case overview, diagnostics, general, update, face, patterns, session, terminal, security, notch, conditions, devices, cloud, components
        var title: String {
            switch self {
            case .overview: return L("ui.overview")
            case .diagnostics: return L("diag.title")
            case .general: return L("settings.general")
            case .update: return L("settings.update")
            case .face: return L("home.face")
            case .patterns: return L("patterns.title")
            case .session: return L("home.session")
            case .terminal: return "Terminal · sudo"
            case .security: return L("prefs.prompts")
            case .notch: return L("ui.notch-motion")
            case .conditions: return L("ui.access-conditions")
            case .devices: return L("prefs.macs")
            case .cloud: return "iCloud"
            case .components: return L("prefs.components")
            }
        }
        var symbol: String {
            switch self {
            case .overview: return "rectangle.grid.2x2"
            case .diagnostics: return "stethoscope"
            case .general: return "gearshape"
            case .update: return "arrow.clockwise"
            case .face: return "faceid"
            case .patterns: return "hand.draw"
            case .session: return "lock.display"
            case .terminal: return "terminal"
            case .security: return "checkmark.shield"
            case .notch: return "macbook"
            case .conditions: return "location"
            case .devices: return "desktopcomputer"
            case .cloud: return "icloud"
            case .components: return "puzzlepiece.extension"
            }
        }
        var color: Color {
            switch self {
            case .overview: return .gray
            case .diagnostics: return .orange
            case .general: return .gray
            case .update: return .blue
            case .face: return .green
            case .patterns: return .pink
            case .session: return .indigo
            case .terminal: return Color(white: 0.28)
            case .security: return .blue
            case .conditions: return .teal
            case .notch: return .purple
            case .devices: return .indigo
            case .components: return .gray
            case .cloud: return .cyan
            }
        }
    }

    // Keep destinations aligned with the controls: cameras live under Face › Recognition;
    // standby/power controls live under General, not Access Conditions.
    private static func searchTerms(for destination: Page) -> String {
        let keys: [String]
        let aliases: String
        switch destination {
        case .diagnostics:
            keys = ["diag.title", "diag.privacy", "diag.test", "feature.checkAll", "feature.reinstallAll"]
            aliases = "repair reinstall check features 복구 재설치 점검 기능 diagnostics test order priority lock PIN sudo Touch ID system.preferences.security 진단 테스트 순서 우선순위 잠금 인증"
        case .overview:
            keys = ["settings.overview.status", "settings.version", "set.diagnose", "uninstall.action"]
            aliases = "overview status diagnostics uninstall 개요 상태 진단 제거"
        case .general:
            keys = ["menu.login", "ui.show-dock", "ui.show-menu", "settings.menuIcon",
                    "camera.keepOnAC.title", "camera.keepOnAC.desc", "camera.always.title"]
            aliases = "general startup login dock menu bar camera name device location place power profiles standby always charging battery ac adapter plugged connected 일반 시작 로그인 독 메뉴 막대 카메라 이름 기기 장소 위치 전원 프로필 대기 항상 충전 배터리 전원연결 연결"
        case .update:
            keys = ["settings.version", "settings.update"]
            aliases = "update version automatic updates 업데이트 버전 자동 업데이트"
        case .face:
            keys = ["face.tab.faces", "ui.recognition", "face.tab.data", "set.face.setup",
                    "set.face.append", "set.face.reenroll", "camera.primary", "camera.backup",
                    "set.behavior.camera", "set.behavior.camera.auto", "face.turn.title",
                    "face.attention.title", "face.blink.title", "face.gaze.title", "face.history.clear", "face.history.keep", "history.show", "history.sync.title",
                    "ui.mugshot-wait", "ui.mugshot-lock-limit", "ui.mugshot-timing",
                    "camera.noBackup", "camera.disconnected"]
            aliases = "face enrollment library recognition threshold sensitivity model confidence head turn blink gaze history images privacy data timing wait timeout 얼굴 등록 라이브러리 인식 임계값 민감도 모델 정확도 고개 깜박임 시선 기록 이미지 개인정보 데이터 시간 대기 제한 " + SettingsPolicy.cameraTerms.joined(separator: " ")
        case .patterns:
            keys = ["shape.title", "path.title", "patterns.methods", "patterns.unlock.title", "patterns.visible.title"]
            aliases = "patterns finger shape draw path trackpad gesture beta unlock 패턴 손가락 모양 위치 그리기 트랙패드 제스처 베타 잠금 해제"
        case .session:
            keys = ["set.lockscreen.configure", "set.lockscreen.accessibility", "set.lockscreen.hover",
                    "set.lockscreen.input", "set.lockscreen.triggers", "security.lid.title"]
            aliases = "session lock screen unlock password accessibility lid hover keyboard 세션 잠금 화면 해제 암호 손쉬운 사용 덮개 마우스 키보드"
        case .terminal:
            keys = ["order.sudo.title", "order.reattach.title", "components.sudo.title"]
            aliases = "terminal sudo touch id pam 터미널 인증"
        case .security:
            keys = ["dialog.admin.title", "dialog.restoreFocus", "dialog.keychain.title", "autofill.title",
                    "security.confirm.title", "security.keychain.title", "dialog.grace.title"]
            aliases = "security administrator prompts keychain autofill password 관리자 보안 암호 키체인 자동 완성"
        case .components:
            keys = ["components.section", "components.guard.title", "token.title", "security.token.idle.title", "security.token.liveness.title"]
            aliases = "install pam sudo smart card token 설치 스마트 카드 토큰"
        case .notch:
            keys = ["ui.preview", "notch.messages", "notch.defaultText", "notch.haptics", "notch.haptics.help"]
            aliases = "haptic haptics vibration trackpad hover 햅틱 진동 트랙패드 호버 notch motion animation glow color border brightness radius speed icon style success warning error 노치 움직임 애니메이션 발광 색상 테두리 밝기 반경 속도 아이콘 스타일 성공 경고 오류"
        case .conditions:
            keys = ["ui.mugshot-profiles", "profiles.automatic", "profiles.include", "profiles.mac",
                    "cond.wifi", "cond.location", "cond.phone", "ui.mugshot-radius"]
            aliases = "conditions profiles automatic location place mac device wifi network ssid iphone proximity bluetooth 조건 프로필 자동 장소 위치 기기 와이파이 네트워크 아이폰 근접 블루투스"
        case .devices:
            keys = ["prefs.alias", "prefs.browse", "prefs.required", "diag.peer", "peer.forget", "peer.unlock.approve", "peer.pair"]
            aliases = "devices mac pairing approval bonjour 기기 맥 페어링 승인 연결 해제"
        case .cloud:
            keys = ["prefs.drive", "ui.sync-preferences-via-icloud-drive", "ui.manage-encrypted-face-sync", "history.sync.title"]
            aliases = "icloud sync synchronization 동기화"
        }
        return ([destination.title, aliases] + keys.map { L($0) }).joined(separator: " ")
    }

    // Bundle localization stays fixed for the running app. Preserve sidebar search order.
    private static let searchIndex = Page.allCases.map { (page: $0, terms: searchTerms(for: $0)) }

    private var searchResults: [Page] {
        let words = settingsSearch.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return Self.searchIndex.compactMap { entry in
            words.allSatisfy { entry.terms.localizedStandardContains($0) } ? entry.page : nil
        }
    }

    private var isSearching: Bool {
        !settingsSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func openSearchResult(_ destination: Page) {
        if destination == .face {
            let target = SettingsPolicy.faceDestination(settingsSearch,
                data: [L("face.tab.data"), L("face.history.clear"), L("face.history.keep"), L("history.show"), L("history.sync.title")],
                security: [L("face.turn.title"), L("face.attention.title"), L("face.blink.title"), L("face.gaze.title")],
                recognition: [L("camera.primary"), L("camera.backup"), L("ui.recognition"),
                              L("camera.noBackup"), L("camera.disconnected"), L("set.behavior.camera.auto"),
                              L("ui.mugshot-wait"), L("ui.mugshot-lock-limit"), L("ui.mugshot-timing"),
                              "recognition", "threshold", "sensitivity", "임계값", "민감도", "model", "모델", "인식",
                              "timing", "wait", "timeout", "시간", "대기", "제한"])
            switch target {
            case .data: faceSection = .data
            case .security: faceSection = .security
            case .recognition: faceSection = .recognition
            case .faces: faceSection = .faces
            }
        }
        page = destination
        settingsSearch = ""
    }

    private func links(_ pages: [Page]) -> some View {
        ForEach(pages, id: \.self) { item in
            Label { Text(item.title) } icon: { SidebarTile(symbol: item.symbol, color: item.color) }
                .tag(item)
        }
    }

    @ObservedObject private var sealHelper = HelperManager.shared
    @State private var confirmingLockDisable = false
    @State private var faceSection = FaceSection.faces
    @State private var appliedThreshold = Settings.shared.threshold
    @State private var thresholdWork: DispatchWorkItem?
    /// Set by a link to Face Library: the Face page then opens scrolled to it.
    @State private var showLibrary = false

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                if isSearching {
                    let results = searchResults
                    if results.isEmpty {
                        Text(L("settings.search.empty"))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isStaticText)
                    } else {
                        ForEach(results, id: \.self) { destination in
                            Button { openSearchResult(destination) } label: {
                                Label {
                                    Text(destination.title)
                                } icon: {
                                    SidebarTile(symbol: destination.symbol, color: destination.color)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    links([.overview, .face])
                    Section(L("ui.authentication")) { links([.session, .terminal, .security, .patterns, .conditions, .devices]) }
                    Section(L("ui.settings")) { links([.general, .notch, .cloud, .components, .update, .diagnostics]) }
                }
            }
            .listStyle(.sidebar)
            // The system's field: the list scrolls under it, and Escape, Command-F and its clear button are native.
            .searchable(text: $settingsSearch, placement: .sidebar, prompt: L("settings.search.placeholder"))
            .onSubmit(of: .search) {
                if isSearching, let first = searchResults.first { openSearchResult(first) }
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 280)
        } detail: {
            detailPage(page ?? .overview).id(page)
        }
        .frame(minWidth: Self.minimum.width, minHeight: Self.minimum.height)
        .confirmationDialog(L("lock.disable.confirm.title"), isPresented: $confirmingLockDisable) {
            Button(L("ui.turn-off"), role: .destructive, action: disableLockScreenUnlock)
            Button(L("ui.cancel-action"), role: .cancel) {}
        } message: { Text(L("lock.disable.confirm.body")) }
        .onChange(of: settings.primaryCameraID) { _, _ in sealHelper.scheduleSeal(threshold: settings.threshold) }
        .onChange(of: settings.backupCameraID) { _, _ in sealHelper.scheduleSeal(threshold: settings.threshold) }
        .onChange(of: settings.cameraIndex) { _, _ in sealHelper.scheduleSeal(threshold: settings.threshold) }
        .onChange(of: settings.parallax) { _, _ in sealHelper.scheduleSeal(threshold: settings.threshold) }
        .onChange(of: page) { _, _ in
            note = ""
            NotificationCenter.default.post(name: .mugshotSettingsDismissed, object: nil)
        }
        .onDisappear { stopPreview() }
        .onReceive(NotificationCenter.default.publisher(for: .mugshotSessionInactive)) { _ in stopPreview() }
        .onReceive(NotificationCenter.default.publisher(for: .mugshotSettingsDismissed)) { _ in stopPreview() }
        .onAppear {
            refreshStatus()
            resumeLockSetup()
            fusionDisplays = FusionDisplay.available()
            hasNotch = !NotchHaptics.connectedNotches().isEmpty
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            accessibilityTrusted = LockScreenAccessibility.isTrusted
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)) { _ in
            let latest = HUDText.read(.standard)
            if latest != hudLabels { hudLabels = latest }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mugshotContinueSetup)) { _ in
            refreshStatus()
            resumeLockSetup()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // L'autorisation Accessibilité change hors de l'app. Au retour de
            // Réglages Système, l'interface doit refléter la nouvelle valeur sans
            // demander de fermer puis rouvrir la fenêtre.
            refreshStatus()
            cameras = Cameras.list()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            fusionDisplays = FusionDisplay.available()
            hasNotch = !NotchHaptics.connectedNotches().isEmpty
        }
        .sheet(isPresented: $showingSetup) {
            SetupSheet(flow: setup) {
                showingSetup = false
                refreshStatus()
            }
        }
        .sheet(isPresented: $showingLockSetup) {
            LockScreenSetupSheet(flow: lockSetup) {
                showingLockSetup = false
                refreshStatus()
            }
        }
    }

    // ---- pages ----
    // Every page is one grouped Form: native section cards, headers and footers, so
    // spacing, typography and contrast follow the system in Light and Dark mode.

    private func detailPage(_ destination: Page) -> some View {
        ScrollViewReader { scroll in
            Form {
                // On the overview the hero already explains a blocked install or seal.
                if destination != .overview || !privilegedBlocked { attentionSection }
                switch destination {
                case .overview: overviewPage
                case .diagnostics: AuthenticationDiagnostics(restart: applyDaemon) { page = Page(rawValue: $0) ?? page }
                case .general: generalPage
                case .update: updatePage
                case .face:
                    facePage
                    AuthenticationDiagnostics(probes: [.face])
                case .patterns: PatternsPage()
                case .session:
                    lockScreenPage
                    AuthenticationDiagnostics(probes: [.lock])
                case .terminal: terminalPage
                case .security:
                    dialogsSection
                    SecurityOptions(token: false)
                    AuthenticationDiagnostics(probes: [.admin, .keychain, .system, .privacy])
                case .components:
                    componentsSection
                    if Status.tokenAvailable || tokenActive {
                        SecurityOptions(token: true)
                        AuthenticationDiagnostics(probes: [.token])
                    }
                case .notch: notchPage
                case .conditions: RecognitionOptions()
                case .cloud: cloudPage
                case .devices: PeerOptions(apply: applyDaemon)
                }
                if !note.isEmpty {
                    Section { Text(note).foregroundStyle(.secondary).textSelection(.enabled) }
                }
            }
            .formStyle(.grouped)
            // Green switches; buttons stay neutral, green text means "on" and nothing else.
            .toggleStyle(MugshotSwitch())
            .onAppear {
                guard destination == .face, showLibrary else { return }
                showLibrary = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { scroll.scrollTo("library", anchor: .top) }
            }
        }
        // In the window's toolbar: the content scrolls under its glass.
        .navigationTitle(destination.title)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Untrusted copy or unconfirmed enrollment: privileged checks are refused until fixed.
    @ViewBuilder private var attentionSection: some View {
        if !protectedInstall {
            Section {
                attentionRow(title: L("install.untrusted.title"), detail: L("install.untrusted.detail")) {
                    Button(L("move.reveal"), action: revealApp)
                }
            }
        } else if sealHelper.sealNeedsAttention {
            Section {
                attentionRow(title: sealHelper.sealMessage, detail: sealHelper.sealChanges().joined(separator: "\n")) {
                    if sealHelper.sealPending { ProgressView().controlSize(.small) }
                    if sealHelper.sealState == .outdated {
                        Button(L("seal.restore")) { sealHelper.restoreSealed(); applyDaemon() }
                    }
                    Button(L("seal.confirm")) { sealHelper.scheduleSeal(threshold: settings.threshold) }
                        .disabled(sealHelper.sealPending)
                }
            }
        }
        if componentsStale {
            Section {
                attentionRow(title: L("components.stale.title"),
                             detail: sudoActive ? L("components.stale.detail") : L("components.stale.package")) {
                    if sudoActive {
                        if busy { ProgressView().controlSize(.small) }
                        Button(L("components.update"), action: updateComponents).disabled(busy)
                    }
                }
            }
        }
    }

    private func attentionRow<Actions: View>(title: String, detail: String?,
                                             @ViewBuilder actions: () -> Actions) -> some View {
        // Actions sit under the text: long labels (de, fr) no longer squeeze the explanation.
        VStack(alignment: .trailing, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(mugshotWarning)
                    .accessibilityHidden(true)
                SettingLabel(title: title, detail: detail)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) { actions() }
        }
    }

    // ---- aperçu ----
    @ViewBuilder private var overviewPage: some View {
        Section {
            ForEach([Page.face, .session, .terminal], id: \.self) { item in
                Button { page = item == .terminal && !sudoActive ? .components : item } label: {
                    HStack(spacing: 10) {
                        SidebarTile(symbol: item.symbol, color: item.color)
                        Text(item.title)
                        Spacer(minLength: 8)
                        Text(homeStatus(for: item).title).foregroundStyle(homeStatus(for: item).color)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(MugshotRowButton())
            }
        } header: {
            statusHero.padding(.top, 4).padding(.bottom, 14)
        } footer: {
            automaticFooter
        }
        Section(L("settings.overview.status")) {
            LabeledContent(L("settings.version"), value: appVersion)
            LabeledContent(L("home.face"), value: L(enrolled ? "settings.ready" : "settings.notReady"))
            LabeledContent(L("token.title"), value: L(tokenActive ? "settings.ready" : "settings.notReady"))
            LabeledContent(L("ui.icloud-macs"), value: sync.status)
            LabeledContent(L("camera.primary"), value: primaryCameraStatus)
        }
        supportSection
    }

    /// Face ID replaces the password prompt; it never adds a step or a chooser.
    private var automaticFooter: some View {
        Label {
            Text(L("ui.auth.automatic")).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "faceid").foregroundStyle(.secondary)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private var statusHero: some View {
        VStack(spacing: 12) {
            MugshotWelcomeMark(testing: isTesting, result: testResult?.ok)
            VStack(spacing: 6) {
                Text(bannerTitle)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if showsBannerDetail {
                    Text(bannerDetail)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 420)
                        .transition(.opacity)
                }
            }
            .contentTransition(.opacity)
            HStack {
                if isTesting {
                    ProgressView().controlSize(.small)
                        .frame(height: 33)
                        .accessibilityLabel(bannerTitle)
                } else {
                    let (label, action) = bannerAction
                    Button(label, action: action)
                        .mugshotPrimary()
                        .disabled(busy)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isTesting)
        }
        .frame(maxWidth: .infinity)
        .textCase(nil)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: bannerTitle)
    }

    private func homeStatus(for destination: Page) -> (title: String, color: Color) {
        switch destination {
        case .face:
            return enrolled ? (L("home.enrolled"), Brand.statusGreen)
                            : (L("menu.capability.setup"), .secondary)
        case .session:
            if lockReady { return (L("home.session.on"), Brand.statusGreen) }
            if lockConfigured && enrolled && accessibilityTrusted { return (L("home.privileged.paused"), mugshotWarning) }
            if lockConfigured { return (L("set.lockscreen.permission"), .secondary) }
            return (L("menu.capability.setup"), .secondary)
        case .terminal:
            let key = SettingsPolicy.sudoStatus(installed: sudoActive, mode: settings.sudoMode, ready: privilegedReady)
            switch key {
            case "home.terminal.on": return (L(key), Brand.statusGreen)
            case "home.privileged.paused": return (L(key), mugshotWarning)
            default: return (L(key), .secondary)
            }
        default: return ("", .secondary)
        }
    }

    private var lockConfigured: Bool {
        settings.screenUnlockEnabled && hasPassword
    }
    /// The engine would accept sudo, lock-screen and administrator checks right now.
    private var privilegedReady: Bool { protectedInstall && sealHelper.sealUsable }
    private var lockReady: Bool { enrolled && lockConfigured && accessibilityTrusted && privilegedReady }
    /// Something privileged is set up but the engine would refuse it (seal or install).
    private var privilegedBlocked: Bool { enrolled && (sudoActive || lockConfigured) && !privilegedReady }
    private var showsBannerDetail: Bool {
        isTesting || testResult != nil || !enrolled || (lockConfigured && !accessibilityTrusted)
            || (!sudoActive && !lockReady) || privilegedBlocked
    }
    private var bannerTitle: String {
        if isTesting { return L("banner.testing.title") }
        if let result = testResult {
            return result.ok ? L("notify.test.ok") : result.failure == nil ? L("notify.test.fail") : L("notify.test.title")
        }
        if !enrolled { return L("banner.noface.title") }
        if lockConfigured && !accessibilityTrusted { return L("set.lockscreen.permission") }
        if privilegedBlocked { return protectedInstall ? L("banner.seal.title") : L("install.untrusted.title") }
        if !sudoActive && !lockReady { return L("banner.nosudo.title") }
        return L("banner.ready.title")
    }
    private var bannerDetail: String {
        if isTesting { return L("banner.testing.detail") }
        if let result = testResult {
            return result.ok ? L("banner.test.ok.detail") : result.failure ?? L("banner.test.fail.detail")
        }
        if !enrolled { return L("banner.noface.detail") }
        if lockConfigured && !accessibilityTrusted {
            return L("banner.accessibility.detail")
        }
        if privilegedBlocked { return protectedInstall ? sealHelper.sealMessage : L("install.untrusted.detail") }
        if !sudoActive { return L("banner.nosudo.detail") }
        return L("banner.ready.detail")
    }
    private var bannerAction: (String, () -> Void) {
        if !enrolled { return (L("set.face.setup"), { onEnroll(false) }) }
        if lockConfigured && !accessibilityTrusted {
            return (L("set.lockscreen.accessibility.short"), openAccessibilitySettings)
        }
        if privilegedBlocked {
            return protectedInstall ? (L("seal.confirm"), { sealHelper.scheduleSeal(threshold: settings.threshold) })
                                    : (L("move.reveal"), revealApp)
        }
        if !sudoActive && !lockReady { return (L("banner.nosudo.action"), beginSetup) }
        return (L("banner.ready.action"), runTest)
    }

    // ---- visage ----
    @ViewBuilder private var facePage: some View {
        Section {
            Picker(L("home.face"), selection: $faceSection) {
                ForEach(FaceSection.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        switch faceSection {
        case .faces: facesSection
        case .recognition: recognitionSection
        case .security: FaceSecurityOptions(apply: applyDaemon)
        case .data: FaceDataSection(changed: { refreshStatus(); applyDaemon() }, apply: applyDaemon)
        }
    }

    @ViewBuilder private var facesSection: some View {
        Section {
            LabeledContent {
                Button(enrolled ? L("set.face.reenroll") : L("set.face.setup")) { onEnroll(false) }
            } label: {
                Label(enrolled ? L("set.face.yes") : L("set.face.no"),
                      systemImage: enrolled ? "checkmark.circle.fill" : "person.crop.circle.badge.questionmark")
                    .foregroundStyle(enrolled ? Brand.statusGreen : .secondary)
            }
            if enrolled {
                VStack(spacing: 12) {
                    MugshotAppearancePreview(size: 86, captioned: true)
                    Button(L("set.face.append")) { onEnroll(true) }
                        .mugshotPrimary()
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
            }
            if let r = testResult { testResultRow(r) }
        }

        Section { FaceLibraryView { refreshStatus(); applyDaemon() } }.id("library")
    }

    private func testResultRow(_ r: TestResult) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(r.ok ? Brand.statusGreen : mugshotWarning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(r.ok ? L("notify.test.ok") : r.failure ?? L("notify.test.fail"))
                    .font(.body.weight(.medium))
                // Le moteur renvoie score, nombre de visages vus et luminosité.
                // Les afficher évite le « ça ne marche pas » sans indice.
                Text(r.detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
    }

    // ---- session macOS ----
    @ViewBuilder private var lockScreenPage: some View {
        Section {
            LabeledContent {
                if lockConfigured {
                    Button(L("set.lockscreen.disable")) { confirmingLockDisable = true }
                } else {
                    Button(L("set.lockscreen.configure"), action: configureLockScreenUnlock)
                }
            } label: {
                Label(lockScreenStatus,
                      systemImage: lockReady ? "lock.open.fill"
                      : (lockConfigured ? "exclamationmark.triangle.fill" : "lock.fill"))
                    .foregroundStyle(lockReady ? Brand.statusGreen
                                     : (lockConfigured ? mugshotWarning : .secondary))
            }
            if lockConfigured && !accessibilityTrusted {
                Button(action: openAccessibilitySettings) {
                    Label(L("set.lockscreen.accessibility"), systemImage: "hand.raised.fill")
                }
                .buttonStyle(.link)
            }
        } footer: {
            Text(L("set.lockscreen.desc"))
        }

        if lockConfigured {
            Section {
                Toggle(isOn: $settings.scanOnLidOpen) {
                    SettingLabel(title: L("security.lid.title"), detail: L("security.lid.desc"))
                }
                if settings.hud {
                    Toggle(isOn: $settings.scanOnHover) {
                        SettingLabel(title: L("set.lockscreen.hover"), detail: L("set.lockscreen.hover.help"))
                    }
                }
                Toggle(isOn: $settings.scanOnLockInput) {
                    SettingLabel(title: L("set.lockscreen.input"), detail: L("set.lockscreen.input.help"))
                }
                if settings.scanOnLockInput {
                    LockScreenShortcutRecorder(shortcut: $settings.lockScreenShortcut)
                }
            } header: {
                Text(L("set.lockscreen.triggers"))
            } footer: {
                Text(settings.hud ? L("set.lockscreen.lid.behavior") + " " + L("set.lockscreen.click.behavior")
                                  : L("set.lockscreen.lid.behavior"))
            }
            // The picker draws nothing with a single display: no empty card either.
            if settings.hud && FusionDisplay.choices(in: fusionDisplays).count > 1 {
                Section {
                    LockScreenDisplaysView(displays: fusionDisplays,
                                           selection: $settings.lockHUDDisplay.onChange(applyDaemon))
                }
            }
        } else {
            // What it will do, before anything is set up.
            Section(L("set.lockscreen.triggers")) {
                feature("laptopcomputer", L("set.lockscreen.lid.behavior"))
                feature("cursorarrow.click", L("set.lockscreen.click.behavior"))
                feature("cursorarrow.rays", L("set.lockscreen.hover"), L("set.lockscreen.hover.help"))
                feature("keyboard", L("set.lockscreen.input"), L("set.lockscreen.input.help"))
            }
        }
    }

    private func feature(_ symbol: String, _ title: String, _ detail: String? = nil) -> some View {
        Label { SettingLabel(title: title, detail: detail) } icon: {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
        }
        .accessibilityElement(children: .combine)
    }

    private var lockScreenStatus: String {
        if lockReady { return L("set.lockscreen.on") }
        if lockConfigured && !enrolled { return L("set.face.no") }
        if lockConfigured && !accessibilityTrusted { return L("set.lockscreen.permission") }
        if lockConfigured { return protectedInstall ? sealHelper.sealMessage : L("install.untrusted.title") }
        return L("set.lockscreen.off")
    }

    // ---- terminal ----
    @ViewBuilder private var terminalPage: some View {
        if !sudoActive {
            Section {
                Button { page = .components } label: {
                    Label(L("components.sudo.title") + " · " + L("menu.capability.setup"), systemImage: "puzzlepiece.extension")
                }
            }
        }
        sudoSection
        AuthenticationDiagnostics(probes: [.sudo, .touch])
    }

    private var sudoOrderDetail: String {
        switch settings.sudoMode {
        case "face-first": return "order.sudo.faceFirst"
        case "touchid-first": return "order.sudo.touchIDFirst"
        case "off": return "order.sudo.off"
        default: return "order.sudo.together"
        }
    }

    // ---- Face ID inside Apple's password dialogs, alongside Touch ID and the password ----
    private var sudoSection: some View {
        Section {
            Picker(selection: $settings.sudoMode.onChange(applyDaemon)) {
                Text(L("order.together")).tag("together")
                Text(L("order.faceFirst")).tag("face-first")
                Text(L("order.touchIDFirst")).tag("touchid-first")
                Text(L("order.off")).tag("off")
            } label: {
                SettingLabel(title: L("order.sudo.title"), detail: L(sudoOrderDetail))
            }
            Toggle(isOn: Binding(get: { sudoOrder.preferred }, set: setReattachFirst)) {
                SettingLabel(title: L("order.reattach.title"),
                             detail: L(sudoOrder.preferred && !sudoOrder.applied
                                       ? "order.reattach.pending" : "order.reattach.detail"))
            }
            .disabled(!sudoActive || componentBusy != nil || busy)
            if sudoOrder.preferred && !sudoOrder.applied {
                Button(L("onb.retry")) { setReattachFirst(true) }
                    .disabled(!sudoActive || componentBusy != nil || busy)
            }
        } header: { Text(L("order.sudo.title")) }
    }

    private var dialogsSection: some View {
        Section {
            Picker(selection: $settings.dialogMode.onChange(applyDaemon)) {
                Text(L("order.together")).tag("together")
                Text(L("order.faceFirst")).tag("face-first")
                Text(L("dialog.admin.systemMethods")).tag("off")
            } label: {
                SettingLabel(title: L("dialog.admin.title"),
                             detail: L(settings.dialogMode == "together" ? "dialog.admin.desc"
                                       : settings.dialogMode == "face-first" ? "order.dialog.faceFirst"
                                       : "dialog.admin.systemMethods.desc"))
            }
            if tokenActive && settings.dialogMode != "off" {
                Button(L("dialog.admin.useSmartCard")) {
                    settings.dialogMode = "off"
                    applyDaemon()
                }
            }
            Toggle(isOn: $adminRestoreFocusAfterClick) {
                SettingLabel(title: L("dialog.restoreFocus"), detail: L("dialog.restoreFocus.desc"))
            }.disabled(settings.dialogMode != "together")
            Toggle(isOn: $settings.dialogKeychain.onChange { applyDaemon(); sealHelper.scheduleSeal(threshold: settings.threshold) }) {
                SettingLabel(title: L("dialog.keychain.title"), detail: L("dialog.keychain.desc"))
            }
            Toggle(isOn: $settings.autofillSystem.onChange { sealHelper.scheduleSeal(threshold: settings.threshold) }) {
                SettingLabel(title: L("autofill.title"), detail: L("autofill.desc"))
            }
            if (settings.dialogMode == "together" || settings.dialogKeychain || settings.autofillSystem)
                && !(LoginPasswordStore.isConfigured && accessibilityTrusted && !StalePasswordGuard.rejected) {
                Label(L(StalePasswordGuard.rejected ? "dialog.rejected" : "dialog.requirement"), systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(mugshotWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(L("dialog.section"))
        } footer: {
            automaticFooter
        }
    }

    // ---- system components: install or remove each part from here ----
    private var componentsSection: some View {
        Section {
            // Not set up yet: the guided setup also checks the camera and confirms the enrollment.
            componentRow(title: L("components.sudo.title"), detail: L("components.sudo.desc"),
                         symbol: "terminal", color: Page.terminal.color, installed: sudoActive, component: 1, install: beginSetup)
            componentRow(title: L("components.admin.title"), detail: L("components.admin.desc"),
                         symbol: "lock.shield", color: .orange, installed: adminActive, component: 2)
            if Status.tokenAvailable || tokenActive {
                HStack(spacing: 10) {
                    Label {
                        SettingLabel(title: L("token.title"), detail: L("token.desc"))
                    } icon: {
                        SidebarTile(symbol: "simcard", color: .blue)
                    }
                    Spacer(minLength: 8)
                    if componentBusy == 3 {
                        ProgressView().controlSize(.small).accessibilityLabel(L("token.title"))
                    }
                    // Shows the real state: it moves only once the pairing was made or removed.
                    Toggle(L("token.title"), isOn: Binding(get: { tokenActive }, set: { setComponent(3, enabled: $0) }))
                        .labelsHidden()
                        .disabled(componentBusy != nil || busy)
                }
            }
            LabeledContent {
                Text(guardActive ? L("components.guard.on") : L("components.guard.off"))
                    .foregroundStyle(guardActive ? Brand.statusGreen : .secondary)
            } label: {
                Label {
                    SettingLabel(title: L("components.guard.title"), detail: L("components.guard.desc"))
                } icon: {
                    SidebarTile(symbol: "cross.case", color: .green)
                }
            }
        } header: {
            Text(L("components.section"))
        } footer: {
            Text(L("components.section.footer"))
        }
    }

    private func componentRow(title: String, detail: String, symbol: String, color: Color, installed: Bool,
                              component: Int, install: (() -> Void)? = nil) -> some View {
        LabeledContent {
            HStack(spacing: 10) {
                if componentBusy == component {
                    ProgressView().controlSize(.small).accessibilityLabel(title)
                } else {
                    let paused = installed && !privilegedReady
                    Text(paused ? L("home.privileged.paused")
                         : installed ? L("components.installed") : L("components.notinstalled"))
                        .foregroundStyle(paused ? mugshotWarning : installed ? Brand.statusGreen : .secondary)
                    Button(installed ? L("components.remove") : L("components.install")) {
                        if !installed, let install { install() } else { setComponent(component, enabled: !installed) }
                    }
                    .disabled(componentBusy != nil || busy)
                    .accessibilityLabel("\(installed ? L("components.remove") : L("components.install")): \(title)")
                }
            }
        } label: {
            Label {
                SettingLabel(title: title, detail: detail)
            } icon: {
                SidebarTile(symbol: symbol, color: color)
            }
        }
    }

    private func setReattachFirst(_ enabled: Bool) {
        guard componentBusy == nil, sudoActive else { return }
        componentBusy = 1
        note = ""
        HelperManager.shared.withHelper({ HelperManager.shared.setReattachFirst(enabled, $0) }) { ok, message in
            componentBusy = nil
            refreshStatus()
            if !ok { note = message }
        }
    }

    private func setComponent(_ component: Int, enabled: Bool) {
        componentBusy = component; note = ""
        HelperManager.shared.withHelper({ HelperManager.shared.setComponent(component, enabled: enabled, $0) }) { ok, msg in
            componentBusy = nil
            refreshStatus()
            guard !ok else { return }
            if enabled { note = msg } else { removalFailed(msg, component) }
        }
    }

    // ---- HUD ----
    private func stopPreview() {
        if let preview, preview.isRunning { preview.terminate() }
        preview = nil
    }

    private func previewNotch() {
        stopPreview()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Paths.helpersDir).appendingPathComponent("faceid-hud")
        process.arguments = ["--preview", "--size", notchSize, "--motion", notchMotion, "--style", notchStyle,
                             "--speed", String(notchSpeed), "--icon", notchIcon, "--state", previewState, "--event-style", eventStyle.wrappedValue,
                             "--event-motion", eventMotion.wrappedValue]
        do {
            try process.run()
            preview = process
            previewError = ""
        } catch { previewError = error.localizedDescription }
    }

    private var eventStyle: Binding<String> {
        switch previewState {
        case "warning": return $warningStyle
        case "error": return $errorStyle
        default: return $successStyle
        }
    }

    private var eventMotion: Binding<String> {
        switch previewState {
        case "warning": return $warningMotion
        case "error": return $errorMotion
        default: return $successMotion
        }
    }

    private var eventTint: Color {
        switch previewState {
        case "warning": return .orange
        case "error": return .red
        case "success": return .green
        default: return notchStyle == "ice" ? .cyan : .green
        }
    }

    @ViewBuilder private func previewIcon(_ symbol: String, scan: Bool) -> some View {
        let icons = ["face": "person.crop.circle", "shield": "checkmark.shield", "focus": "viewfinder", "iris": "eye"]
        let image = Image(systemName: scan ? icons[notchIcon] ?? symbol : symbol).font(.system(size: 34)).foregroundStyle(eventTint)
        let effect = scan ? "pulse" : eventMotion.wrappedValue
        let fast = notchMotion == "quick"
        if reduceMotion || notchMotion == "reduced" || effect == "still" {
            image
        } else if effect == "pulse" {
            image.symbolEffect(.pulse, options: .speed(notchSpeed * (fast ? 2 : 1)), value: previewState + effect)
        } else {
            image.phaseAnimator([0, 1, 2, 3, 4, 5], trigger: previewState + effect) { content, phase in
                content
                    .offset(x: effect == "shake" ? [CGFloat(0), -3, 3, -2, 2, 0][phase] : 0)
                    .offset(y: effect == "lift" ? [CGFloat(0), -5, -2, 0, 0, 0][phase] : 0)
                    .scaleEffect(effect == "bounce" ? [CGFloat(1), 0.84, 1.09, 0.98, 1, 1][phase] : 1)
            } animation: { phase in
                .easeInOut(duration: phase == 0 ? 1.25 : (fast ? 0.05 : 0.085) / notchSpeed)
            }
        }
    }

    private var statePreview: some View {
        let scan = previewState == "scan"
        let style = scan ? (["glow", "ice"].contains(notchStyle) ? "glow" : "standard") : eventStyle.wrappedValue
        let scanSymbol = ["fusion", "glow"].contains(notchStyle) ? "face.smiling" : "faceid"
        let symbol = scan ? scanSymbol : previewState == "success" ? "checkmark.circle" :
            previewState == "warning" ? "exclamationmark.triangle" : "lock"
        return VStack(spacing: 14) {
            Picker(L("ui.preview"), selection: $previewState) {
                Text(L("ui.mugshot-scan")).tag("scan")
                Text(L("ui.mugshot-success")).tag("success")
                Text(L("ui.mugshot-warning")).tag("warning")
                Text(L("ui.mugshot-error")).tag("error")
            }.labelsHidden().pickerStyle(.segmented)
            HStack(spacing: 12) {
                previewIcon(symbol, scan: scan)
                    .overlay {
                        if scan && !reduceMotion && notchMotion != "reduced" {
                            LinearGradient(colors: [.clear, eventTint, .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 38, height: 1.5)
                                // A few sweeps after each change. Endless, it laid out the whole form on every frame.
                                .phaseAnimator(Array(0...6), trigger: "\(sweeps) \(notchStyle) \(notchMotion) \(notchSpeed)") { line, phase in
                                    line.offset(y: phase % 2 == 0 ? -12 : 12).opacity(phase == 0 ? 0 : 1)
                                } animation: { _ in
                                    .easeInOut(duration: (notchMotion == "quick" ? 0.6 : 1.1) / notchSpeed)
                                }
                                .onAppear { sweeps += 1 }
                        }
                    }
                let scene = previewState == "warning" ? "light" : previewState == "error" ? "mismatch" : previewState
                let copy = HUDText.resolve(scene, request: "Mugshot", values: hudLabels)
                VStack(alignment: .leading) {
                    Text(verbatim: copy.title).font(.headline)
                    Text(verbatim: copy.message).font(.caption)
                }.foregroundStyle(.white).lineLimit(1).frame(maxWidth: 170, alignment: .leading)
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
            .background(.black, in: Capsule())
            .overlay(Capsule().stroke(previewTint(borderColor, fallback: eventTint), lineWidth: style == "standard" ? 0 : 1.5))
            .shadow(color: style == "glow" ? previewTint(glowColor, fallback: eventTint).opacity(glowBrightness) : .clear, radius: glowRadius * 0.56)
            .scaleEffect(notchSize == "compact" ? 0.84 : notchSize == "large" ? 1.18 : 1)
            .frame(maxWidth: .infinity, minHeight: 118)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
            .animation(reduceMotion || notchMotion == "reduced" ? nil : .easeInOut(duration: 0.18), value: notchSize)
            if !scan {
                Picker(L("ui.mugshot-appearance"), selection: eventStyle) {
                    Text(L("ui.standard")).tag("standard")
                    Text(L("ui.mugshot-outline")).tag("outline")
                    Text(L("set.notch.glow")).tag("glow")
                }
                Picker(L("ui.animation"), selection: eventMotion) {
                    Text(L("ui.mugshot-still")).tag("still")
                    Text(L("ui.mugshot-pulse")).tag("pulse")
                    Text(L("ui.mugshot-bounce")).tag("bounce")
                    Text(L("ui.mugshot-shake")).tag("shake")
                    Text(L("notch.lift")).tag("lift")
                }.disabled(reduceMotion || notchMotion == "reduced")
            }
        }
        .frame(maxWidth: .infinity)
        .pickerStyle(.segmented)
    }

    @ViewBuilder private var notchPage: some View {
        Section {
            Toggle(isOn: $settings.hud.onChange(applyDaemon)) {
                SettingLabel(title: L("set.behavior.hud"), detail: L("set.behavior.hud.help"))
            }
        }
        ScreenFillControls()
        // Always shown: sudo, the lock screen and administrator prompts use the HUD whatever
        // the switch above says.
        Section {
            statePreview
            LabeledContent {
                Button(L("ui.preview"), action: previewNotch)
            } label: {
                SettingLabel(title: L("ui.preview.desc"))
                if !previewError.isEmpty {
                    Text(previewError).font(.callout).foregroundStyle(.red)
                }
            }
        }
        Section(L("ui.mugshot-scan")) {
            stacked(L("set.notch.style")) {
                Picker(L("set.notch.style"), selection: $notchStyle) {
                    Text(L("set.notch.fusion")).tag("fusion")
                    Text(L("set.notch.glow")).tag("glow")
                    Text("Face ID").tag("faceid")
                    Text("Ice").tag("ice")
                }
            }
            stacked(L("ui.notch-size")) {
                Picker(L("ui.notch-size"), selection: $notchSize) {
                    Text(L("ui.compact")).tag("compact")
                    Text(L("ui.standard")).tag("standard")
                    Text(L("ui.large")).tag("large")
                }
            }
            stacked(L("ui.animation"), reduceMotion ? L("ui.reduce-motion-is-on") : nil) {
                // The system setting wins: show what is really used.
                Picker(L("ui.animation"), selection: reduceMotion ? .constant("reduced") : $notchMotion) {
                    Text(L("ui.smooth")).tag("smooth")
                    Text(L("ui.quick")).tag("quick")
                    Text(L("ui.reduced")).tag("reduced")
                }
                .disabled(reduceMotion)
            }
            Picker(L("notch.icon"), selection: $notchIcon) {
                ForEach(["theme", "face", "shield", "focus", "iris"], id: \.self) { icon in
                    Text(L("notch.icon." + icon)).tag(icon)
                }
            }
            LabeledContent(L("notch.speed"), value: String(format: "%.2f×", notchSpeed))
            Slider(value: $notchSpeed, in: 0.75...2, step: 0.25)
                .accessibilityLabel(L("notch.speed"))
                .disabled(reduceMotion || notchMotion == "reduced")
            // Turning it on gives a sample right away: the finger is still on the trackpad.
            Toggle(isOn: $notchHaptics.onChange { if notchHaptics { NotchHaptics.tap() } }) {
                SettingLabel(title: L("notch.haptics"),
                             detail: L("notch.haptics.help") + (hasNotch ? "" : "\n" + L("notch.haptics.none")))
            }
        }
        Section(L("notch.effects")) {
            notchColor(L("notch.border.color"), selection: $borderColor)
            notchColor(L("notch.glow.color"), selection: $glowColor)
            LabeledContent(L("notch.glow.intensity")) {
                Slider(value: $glowRadius, in: 0...40, step: 1)
                    .accessibilityLabel(L("notch.glow.intensity"))
            }
            LabeledContent(L("notch.glow.brightness")) {
                Slider(value: $glowBrightness, in: 0...1, step: 0.05)
                    .accessibilityLabel(L("notch.glow.brightness"))
            }
        }
        NotchMessageEditor(hudLabels: hudLabels)
    }

    private func previewTint(_ hex: String, fallback: Color) -> Color {
        guard let rgb = UInt32(hex, radix: 16), hex.count == 6 else { return fallback }
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }

    private func notchColor(_ title: String, selection: Binding<String>) -> some View {
        HStack {
            ColorPicker(title, selection: Binding(get: {
                guard let rgb = UInt32(selection.wrappedValue, radix: 16) else { return .green }
                return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                             blue: Double(rgb & 255) / 255)
            }, set: { color in
                guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                selection.wrappedValue = String(format: "%02X%02X%02X",
                    Int((rgb.redComponent * 255).rounded()), Int((rgb.greenComponent * 255).rounded()),
                    Int((rgb.blueComponent * 255).rounded()))
            }), supportsOpacity: false)
            Button(L("notch.defaultText")) { selection.wrappedValue = "" }
                .disabled(selection.wrappedValue.isEmpty)
        }
    }

    /// A segmented control at the end of its row like every other control, or under its label where
    /// long names (de, ru) or a narrow window leave no room.
    private func stacked<Control: View>(_ title: String, _ detail: String? = nil,
                                        @ViewBuilder control: () -> Control) -> some View {
        let label = SettingLabel(title: title, detail: detail).accessibilityHidden(true)
        let segments = control().labelsHidden().pickerStyle(.segmented).fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                label
                Spacer(minLength: 12)
                segments
            }
            VStack(alignment: .leading, spacing: 8) {
                label
                segments
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                label
                control().labelsHidden().pickerStyle(.menu)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    // ---- reconnaissance ----
    @ViewBuilder private var recognitionSection: some View {
        Section {
            if cameras.isEmpty {
                Label(L("set.behavior.camera.none"), systemImage: "video.slash")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !cameras.isEmpty {
                let primary = settings.primaryCameraID ?? cameras.first { $0.id == settings.cameraIndex }?.uniqueID ?? ""
                Picker(L("camera.primary"), selection: Binding(get: { primary }, set: { id in
                    settings.primaryCameraID = id
                    if id == settings.backupCameraID { settings.backupCameraID = "" }
                    applyDaemon()
                })) {
                    Text(L("set.behavior.camera.auto")).tag("")
                    if !primary.isEmpty && !cameras.contains(where: { $0.uniqueID == primary }) {
                        Text(L("camera.disconnected")).tag(primary)
                    }
                    ForEach(cameras) { Text($0.name).tag($0.uniqueID) }
                }
                Picker(L("camera.backup"), selection: $settings.backupCameraID.onChange(applyDaemon)) {
                    Text(L("camera.noBackup")).tag("")
                    if !settings.backupCameraID.isEmpty &&
                        !cameras.contains(where: { $0.uniqueID == settings.backupCameraID }) {
                        Text(L("camera.disconnected")).tag(settings.backupCameraID)
                    }
                    ForEach(cameras.filter { $0.uniqueID != primary }) { Text($0.name).tag($0.uniqueID) }
                }
            }
            cameraStandbyToggle
        } header: {
            Label(L("set.behavior.camera"), systemImage: "video")
        }
        .onAppear { cameras = Cameras.list() }

        Section {
            sensitivityControl
        }

        FaceModelSection()

        Section {
            LabeledContent(L("ui.mugshot-wait")) {
                Stepper(String(format: "%.1f s", settings.faceWait),
                        value: $settings.faceWait.onChange(applyDaemon), in: 2.5...8, step: 0.5)
                    .monospacedDigit()
            }
            LabeledContent(L("ui.mugshot-lock-limit")) {
                Stepper(String(format: "%.1f s", settings.lockWait),
                        value: $settings.lockWait.onChange(applyDaemon), in: 4.5...6, step: 0.5)
                    .monospacedDigit()
            }
        } header: {
            Text(L("ui.mugshot-timing"))
        } footer: {
            Text(L("ui.mugshot-timing-help"))
        }

        // The test-only slider is independent of privileged scan limits.
        Section {
            LabeledContent(L("set.recognition.timeout")) {
                HStack(spacing: 10) {
                    Slider(value: $settings.timeout.onChange(applyDaemon), in: 3...15, step: 1)
                        .frame(minWidth: 120, maxWidth: 220)
                        .accessibilityLabel(L("set.recognition.timeout"))
                        .accessibilityValue("\(Int(settings.timeout)) s")
                    Text("\(Int(settings.timeout)) s")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 30, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
        } header: {
            Text(L("set.testonly.header"))
        } footer: {
            Text(L("ui.mugshot-test-help"))
        }

        Section {
            Button {
                NSWorkspace.shared.open(URL(string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
            } label: {
                Label {
                    Text(L("set.behavior.camera.system"))
                } icon: {
                    MugshotIcon(glyph: .camera, size: 16)
                }
            }
            .buttonStyle(.link)
        }
    }

    /// Trois crans plutôt qu'une similarité cosinus brute : « 0,36 » ne veut rien dire
    /// pour qui n'a pas lu le code. La valeur exacte reste accessible en dessous.
    @ViewBuilder private var sensitivityControl: some View {
        stacked(L("set.behavior.sensitivity"), L(Sensitivity.nearest(settings.threshold).detailKey)) {
            Picker(L("set.behavior.sensitivity"), selection: Binding(
                get: { Sensitivity.nearest(settings.threshold) },
                set: { settings.threshold = $0.threshold; appliedThreshold = $0.threshold; applyDaemon(); HelperManager.shared.scheduleSeal(threshold: settings.threshold) }
            )) {
                ForEach(Sensitivity.allCases) { level in
                    Text(L(level.labelKey)).tag(level)
                }
            }
        }

        // The engine applies max(0.36, sealed threshold) to sudo, the lock screen and
        // administrator prompts: a lower value only affects the non-privileged test.
        if settings.threshold < HelperManager.privilegedFloor - 0.0005 {
            Label(L("set.behavior.sensitivity.floor"), systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(mugshotWarning)
                .fixedSize(horizontal: false, vertical: true)
        }

        DisclosureGroup(L("set.behavior.sensitivity.advanced")) {
            LabeledContent {
                HStack(spacing: 10) {
                    // Jamais à chaque incrément : le moteur redémarrerait une dizaine de fois.
                    Slider(value: $settings.threshold, in: 0.30...0.50, step: 0.01) {
                        EmptyView()
                    } minimumValueLabel: {
                        Text(L("set.sensitivity.lenient")).font(.caption).foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Text(L("set.sensitivity.strict")).font(.caption).foregroundStyle(.secondary)
                    }
                    // Once the value rests, however it was moved (pointer, arrow keys, VoiceOver).
                    .onChange(of: settings.threshold) { _, value in
                        thresholdWork?.cancel()
                        guard value != appliedThreshold else { return }
                        let work = DispatchWorkItem {
                            appliedThreshold = value
                            applyDaemon()
                            HelperManager.shared.scheduleSeal(threshold: value)
                        }
                        thresholdWork = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
                    }
                        .frame(minWidth: 200, maxWidth: 300)
                        .accessibilityLabel(L("set.behavior.sensitivity"))
                        .accessibilityValue(String(format: "%.2f", settings.threshold))
                    Text(String(format: "%.2f", settings.threshold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 30, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            } label: {
                SettingLabel(title: L("set.behavior.sensitivity"), detail: L("set.behavior.sensitivity.desc"))
            }
        }
    }

    @State private var checkingDrive = false
    @State private var driveAvailable: Bool?

    // ---- iCloud ----
    @ViewBuilder private var cloudPage: some View {
        Section {
            Toggle(isOn: $sync.enabled) {
                SettingLabel(title: L("ui.sync-preferences-via-icloud-drive"), detail: sync.status)
            }
            Button(L("ui.manage-encrypted-face-sync")) { showLibrary = true; faceSection = .faces; page = .face }
                .buttonStyle(.link)
            Button(L("history.sync.title") + "…") { faceSection = .data; page = .face }
                .buttonStyle(.link)
        } footer: {
            Text(L("ui.sync.desc"))
        }
        Section {
            HStack {
                Button(L("prefs.drive")) { checkingDrive = true }
                    .disabled(checkingDrive)
                Spacer()
                if checkingDrive {
                    ProgressView().controlSize(.small)
                } else if let driveAvailable {
                    Label(L(driveAvailable ? "diag.ready" : "diag.blocked"),
                          systemImage: driveAvailable ? "checkmark.circle" : "exclamationmark.triangle")
                }
            }
            .task(id: checkingDrive) {
                guard checkingDrive else { return }
                let available = await Task.detached(priority: .utility) {
                    let fm = FileManager.default
                    let drive = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
                    return fm.ubiquityIdentityToken != nil && fm.isUbiquitousItem(at: drive)
                }.value
                guard !Task.isCancelled else { return }
                driveAvailable = available
                checkingDrive = false
            }
        } footer: { Text(L("prefs.driveHelp")) }
    }

    private var primaryCameraStatus: String {
        if let id = settings.primaryCameraID {
            guard !id.isEmpty else { return L("set.behavior.camera.auto") }
            return cameras.first { $0.uniqueID == id }?.name ?? L("camera.disconnected")
        }
        guard settings.cameraIndex >= 0 else { return L("set.behavior.camera.auto") }
        return cameras.first { $0.id == settings.cameraIndex }?.name ?? L("camera.disconnected")
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return "\(version) (\(build))"
    }

    private var cameraStandbyToggle: some View {
        StandbyOptions()
    }

    @ViewBuilder private var generalPage: some View {
        Section {
            Toggle(L("menu.login"), isOn: Binding(get: { loginEnabled }, set: { desired in
                guard let controller = NSApp.delegate as? AppController else { return }
                if controller.loginEnabled != desired { controller.toggleLogin() }
                loginEnabled = controller.loginEnabled
            }))

            Toggle(L("ui.show-dock"), isOn: $showDock)
                .onChange(of: showDock) { _, on in
                    if !on { showMenuBar = true }
                    (NSApp.delegate as? AppController)?.applyVisibility()
                }
            Toggle(L("ui.show-menu"), isOn: $showMenuBar)
                .onChange(of: showMenuBar) { _, on in
                    if !on { showDock = true }
                    (NSApp.delegate as? AppController)?.applyVisibility()
                }
            Picker(L("settings.menuIcon"), selection: $menuIcon) {
                ForEach(["default", "face", "shield", "camera"], id: \.self) {
                    Text(L("settings.menuIcon." + $0)).tag($0)
                }
            }
            .onChange(of: menuIcon) { _, _ in (NSApp.delegate as? AppController)?.applyMenuIcon() }
        }
        .onAppear { loginEnabled = (NSApp.delegate as? AppController)?.loginEnabled ?? false }
        Section(L("set.behavior.camera")) { cameraStandbyToggle }
    }

    @ViewBuilder private var updatePage: some View {
        Section {
            LabeledContent(L("settings.version"), value: appVersion)
            if let controller = (NSApp.delegate as? AppController)?.updater {
                UpdateControls(controller: controller)
            } else {
                Text(L("settings.update.unavailable")).foregroundStyle(.secondary)
            }
        }
    }

    private var supportSection: some View {
        Section {
            HStack {
                Button(L("set.diagnose")) { copyDiagnostics() }
                Spacer()
                Button(role: .destructive) { confirmUninstall() } label: {
                    Text(L("uninstall.action")).foregroundStyle(.red)   // buttons ignore the role's colour
                }
                .disabled(busy)
            }
        }
    }

    // ---- actions ----
    private func refreshStatus() {
        sudoOrder = Status.sudoOrder
        adminActive = Status.adminActive
        guardActive = Status.guardActive
        tokenActive = Status.tokenActive
        protectedInstall = InstallIntegrity.isProtected()
        enrolled = Status.enrolled
        accessibilityTrusted = LockScreenAccessibility.isTrusted
        hasPassword = settings.screenUnlockEnabled && LoginPasswordStore.isConfigured && !StalePasswordGuard.rejected
        // After the flags above: whether the seal is needed depends on them.
        HelperManager.shared.refreshSealState()
        if checkingComponents {
            pendingComponentCheck = true
            return
        }
        checkComponents(retries: 3)
    }

    private func checkComponents(retries: Int) {
        checkingComponents = true
        let generation = UUID()
        componentGeneration = generation
        DispatchQueue.global(qos: .utility).async {
            let stale = SystemComponents.stale()
            DispatchQueue.main.async {
                if pendingComponentCheck {
                    pendingComponentCheck = false
                    checkComponents(retries: 3)
                    return
                }
                checkingComponents = false
                componentsStale = stale
                // The installer opens the app before it has placed the components: look again.
                if stale && retries > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        if componentsStale && componentGeneration == generation && NSApp.isActive {
                            checkComponents(retries: retries - 1)
                        }
                    }
                }
            }
        }
    }

    /// Same helper path as enabling sudo: reinstalls the PAM module and authorization plugin
    /// from this app's signed copies.
    private func updateComponents() {
        busy = true; note = ""
        HelperManager.shared.withHelper({ HelperManager.shared.enableSudo($0) }) { ok, msg in
            DispatchQueue.main.async {
                busy = false
                refreshStatus()
                note = ok ? L("components.updated") : msg
            }
        }
    }

    private func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    private func applyDaemon() { onApply() }

    private func openAccessibilitySettings() {
        configureLockScreenUnlock()
    }

    private func configureLockScreenUnlock() {
        guard enrolled else {
            showLockScreenAlert(title: L("set.lockscreen.needface"),
                                message: L("set.lockscreen.needface.desc"))
            return
        }

        showingLockSetup = true
    }

    private func resumeLockSetup() {
        guard enrolled, UserDefaults.standard.bool(forKey: LockScreenSetupFlow.pendingKey),
              !showingSetup else { return }
        showingLockSetup = true
    }

    private func disableLockScreenUnlock() {
        settings.screenUnlockEnabled = false
        _ = LoginPasswordStore.delete()
        hasPassword = false
        note = L("set.lockscreen.disabled")
    }

    private func showLockScreenAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L("onb.close"))
        alert.runModal()
    }

    private func beginSetup() {
        note = ""
        setup.reset()
        showingSetup = true
        setup.start()
    }

    /// Un échec ici mérite une alerte : l'utilisateur vient de demander une action, elle n'a pas
    /// eu lieu, et une note grise ne le lui dit pas.
    private func removalFailed(_ message: String, _ component: Int) {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = L("uninstall.failed.title")
        a.informativeText = message
        if component == 1 {
            a.informativeText += "\n\n" + L("uninstall.failed.manual")
            a.addButton(withTitle: L("uninstall.failed.copy"))
        }
        a.addButton(withTitle: L("onb.close"))
        if a.runModal() == .alertFirstButtonReturn, component == 1 {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("sudo \(shq(Paths.mugshotctl)) uninstall --sudo", forType: .string)
        }
    }

    private func runTest() {
        guard !isTesting else { return }
        isTesting = true
        testResult = nil
        DispatchQueue.global().async {
            let r = Run.faceid(["verify"], env: Settings.shared.env)
            let out = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                isTesting = false
                // This test is non-privileged: also say whether sudo and the lock screen
                // would accept it (seal, install).
                HelperManager.shared.refreshSealState()
                let ok = r.code == 0 && out.split(whereSeparator: \.isWhitespace).contains("OK")
                // Camera or hardware errors ("ERR camera-unavailable") are not a face mismatch.
                let code = out.split(separator: "\n").lazy
                    .compactMap { $0.hasPrefix("ERR ") ? String($0.dropFirst(4)).trimmingCharacters(in: .whitespaces) : nil }
                    .first
                let described = EnrollController.describe(code)
                testResult = TestResult(ok: ok, detail: out + "\n" + HelperManager.shared.sealSummary,
                                        failure: ok || code == nil || described == code ? nil : described)
            }
        }
    }

    /// Le rapport que `diagnose.sh` produit, dans le presse-papiers. C'est exactement
    /// ce qu'on demande de coller dans un ticket, et il n'était accessible qu'en
    /// clonant le dépôt.
    private func copyDiagnostics() {
        note = L("set.diagnose.running")
        DispatchQueue.global().async {
            let out = Run.bashUser("bash \(shq(Paths.script("diagnose.sh"))) "
                                   + shq(Bundle.main.bundleURL.path)).out
                + "\n" + LockScreenAccessibility.diagnostic + "\n"
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(out, forType: .string)
                note = L("set.diagnose.copied")
            }
        }
    }

    private func shq(_ s: String) -> String {
        "'\(s.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    // ---- désinstallation ----
    private func confirmUninstall() {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = L("uninstall.confirm.title")
        a.informativeText = L("uninstall.confirm.body")
        a.addButton(withTitle: L("uninstall.confirm.ok"))
        a.buttons.first?.hasDestructiveAction = true
        a.addButton(withTitle: L("ui.cancel-action"))

        // Case décochée par défaut : effacer le visage enrôlé est irréversible, et
        // quelqu'un qui réinstalle demain préfère ne pas recommencer l'enrôlement.
        let box = NSButton(checkboxWithTitle: L("uninstall.confirm.data"),
                           target: nil, action: nil)
        box.state = .off
        a.accessoryView = box

        guard a.runModal() == .alertFirstButtonReturn else { return }

        busy = true
        note = L("uninstall.running")
        Uninstaller.run(deleteData: box.state == .on) { outcome in
            busy = false
            if let failure = outcome.failure {
                note = ""
                refreshStatus()
                let a = NSAlert()
                a.alertStyle = .warning
                a.messageText = L("uninstall.incomplete")
                if failure != a.messageText { a.informativeText = failure }
                a.addButton(withTitle: L("onb.close"))
                a.runModal()
                return
            }
            let done = NSAlert()
            done.messageText = L("uninstall.done.title")
            done.informativeText = outcome.steps.map { "• \($0)" }.joined(separator: "\n")
                + "\n\n" + L("uninstall.done.body")
            done.addButton(withTitle: L("uninstall.done.trash"))
            done.addButton(withTitle: L("onb.close"))
            if done.runModal() == .alertFirstButtonReturn {
                Uninstaller.trashAppAndQuit()
            } else {
                Uninstaller.quitOnly()
            }
        }
    }
}

private struct LockScreenShortcutRecorder: View {
    @Binding var shortcut: LockScreenShortcut
    @State private var monitor: Any?
    @State private var pressedModifiers: CGEventFlags = []
    @State private var invalidShortcut = false
    @State private var waitForRelease = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L("set.lockscreen.shortcut"))
                Spacer()
                if monitor == nil && shortcut != .defaultShortcut {
                    Button(L("set.lockscreen.shortcut.reset")) { shortcut = .defaultShortcut }
                        .padding(.vertical, 4).padding(.horizontal, 6).contentShape(Rectangle()).buttonStyle(.link)
                }
                Button {
                    if monitor == nil { startRecording() } else { stopRecording() }
                } label: {
                    if monitor == nil {
                        HStack(spacing: 4) {
                            ForEach(shortcut.keyTitles, id: \.self) { title in
                                Text(title)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.primary)
                                    .padding(.horizontal, 6)
                                    .frame(minWidth: 22, minHeight: 22)
                                    .background(Brand.mint, in: RoundedRectangle(cornerRadius: 5))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 5)
                                            .strokeBorder(Brand.statusGreen.opacity(0.5), lineWidth: 1)
                                    }
                            }
                        }
                    } else {
                        Text(L("set.lockscreen.shortcut.record"))
                            .font(.system(size: 11))
                            .frame(minHeight: 22)
                    }
                }
                .frame(minHeight: 28)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(monitor == nil ? Color.clear : Color.accentColor, lineWidth: 1))
                .buttonStyle(.borderless)
                .accessibilityLabel(L("set.lockscreen.shortcut"))
                .accessibilityValue(monitor == nil ? spokenShortcut : L("set.lockscreen.shortcut.record"))
            }
            if invalidShortcut {
                Text(L("set.lockscreen.shortcut.help"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear(perform: stopRecording)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            stopRecording()
        }
    }

    private var spokenShortcut: String {
        shortcut.keyTitles.map { title in
            switch title {
            case "⌥": return L("set.lockscreen.shortcut.option")
            case "⇧": return L("set.lockscreen.shortcut.shift")
            case "⌘": return L("set.lockscreen.shortcut.command")
            default: return title
            }
        }.joined(separator: " + ")
    }

    private func startRecording() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let modifiers = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
                .intersection(LockScreenShortcut.modifierMask)
            if event.type == .flagsChanged {
                if waitForRelease {
                    waitForRelease = !modifiers.isEmpty
                    return event
                }
                if modifiers.isEmpty, let selection = LockScreenShortcut(modifiers: pressedModifiers) {
                    shortcut = selection
                    stopRecording()
                } else if modifiers.rawValue.nonzeroBitCount >= pressedModifiers.rawValue.nonzeroBitCount {
                    pressedModifiers = modifiers
                }
                return event
            }
            if event.keyCode == kVK_Escape {
                stopRecording()
            } else if !event.isARepeat {
                pressedModifiers = []
                invalidShortcut = true
                waitForRelease = !modifiers.isEmpty
            }
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pressedModifiers = []
        invalidShortcut = false
        waitForRelease = false
    }
}

private struct MugshotWelcomeMark: View {
    let testing: Bool
    let result: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrived = false
    @State private var pointer: CGPoint?

    private let markFrame: CGFloat = 136
    private var hovering: Bool { pointer != nil && !reduceMotion && !testing }
    private var attraction: CGSize {
        guard hovering, let pointer else { return .zero }
        let center = markFrame / 2
        return CGSize(width: (pointer.x - center) * 0.05, height: (pointer.y - center) * 0.04 - 1)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MugshotMascot(size: 132)
                .shadow(color: Brand.statusGreen.opacity(0.16), radius: 12, x: 0, y: 6)
                .rotationEffect(.degrees(reduceMotion || testing || hovering ? 0 : -4))
                .scaleEffect(reduceMotion ? 1 : (arrived ? (hovering ? 1.025 : 1) : 0.95))
                .offset(attraction)
                .frame(width: markFrame, height: markFrame)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard !reduceMotion else { return }
                    switch phase {
                    case .active(let location): pointer = location
                    case .ended: pointer = nil
                    }
                }

            if let result {
                Image(systemName: result ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(result ? Brand.statusGreen : mugshotWarning)
                    .offset(x: 2, y: 5)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.72), value: arrived)
        .animation(reduceMotion ? nil : .spring(response: 0.27, dampingFraction: 0.82), value: pointer)
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { pointer = nil }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: testing)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.72), value: result)
        .onAppear { arrived = true }
        .accessibilityHidden(true)
    }
}

private struct MugshotRowButton: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Brand.statusGreen.opacity(configuration.isPressed ? 0.09 : hovering ? 0.045 : 0))
            }
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
    }
}

/// Read-only component freshness check, always off the main thread.
enum SystemComponents {
    /// True when integrations are installed but `componentsCurrent` is false.
    static func stale() -> Bool {
        guard FileManager.default.isExecutableFile(atPath: Paths.mugshotctl) else { return false }
        if let resources = Bundle.main.resourceURL, let current = ComponentFiles.current(resources: resources) {
            return !current
        }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: Paths.mugshotctl)
        process.arguments = ["status", "--json"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // Exit 1 also flags unhealthy authorization rights; the JSON is printed either way.
        guard let status = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let current = status["componentsCurrent"] as? Bool else { return false }
        return !current
    }
}

/// White symbol on a coloured tile, as in System Settings.
private struct SidebarTile: View {
    let symbol: String
    let color: Color
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The system switch in the brand green.
private struct MugshotSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(Brand.statusGreen)
    }
}

/// Title and optional secondary description for a Form row (toggle, picker, value).
struct SettingLabel: View {
    let title: String
    var detail: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Crans de sensibilité exposés à l'utilisateur, adossés au seuil cosinus réel.
enum Sensitivity: String, CaseIterable, Identifiable {
    case lenient, balanced, strict

    var id: String { rawValue }

    var threshold: Double {
        switch self {
        case .lenient:  return 0.33
        case .balanced: return 0.36     // référence OpenCV Zoo (0.363)
        case .strict:   return 0.42
        }
    }
    var labelKey: String { "set.sensitivity.\(rawValue)" }
    var detailKey: String { "set.sensitivity.\(rawValue).detail" }

    /// Le cran le plus proche d'un seuil quelconque : un réglage fait au curseur
    /// avancé doit rester représentable dans le sélecteur.
    static func nearest(_ value: Double) -> Sensitivity {
        allCases.min(by: { abs($0.threshold - value) < abs($1.threshold - value) }) ?? .balanced
    }
}

// Petit utilitaire : exécuter une closure quand un Binding change.
extension Binding {
    func onChange(_ action: @escaping () -> Void) -> Binding<Value> {
        Binding(get: { wrappedValue },
                set: { newValue in wrappedValue = newValue; action() })
    }
}

// Darker amber on light surfaces; brighter amber on dark surfaces.
var mugshotWarning: Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(calibratedRed: 1, green: 0.70, blue: 0.30, alpha: 1)
            : NSColor(calibratedRed: 0.58, green: 0.28, blue: 0.02, alpha: 1)
    })
}

private struct NotchMessageEditor: View {
    @ObservedObject private var sync = PreferenceSync.shared
    @State private var state = "scan"
    @State private var source = "generic"
    @State private var byRequest = false
    let hudLabels: [String: String]

    var body: some View {
        let key = byRequest ? source : state
        let scene = byRequest ? "scan" : state
        let request = HUDText.samples[source] ?? "Mugshot"
        let defaults = HUDText.defaults(scene, request: request)
        let lines = HUDText.resolve(scene, request: request, values: hudLabels)
        Section(L("notch.messages")) {
            Picker(L("notch.scope"), selection: $byRequest) {
                Text(L("notch.state")).tag(false)
                Text(L("notch.source")).tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if !byRequest {
                Picker(L("notch.state"), selection: $state) {
                    ForEach(HUDText.states, id: \.self) { Text(L("notch.state." + $0)).tag($0) }
                }
            }
            if scene != "unlock" {
                Picker(L("notch.source"), selection: $source) {
                    ForEach(HUDText.contexts, id: \.self) { Text(L("notch.source." + $0)).tag($0) }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(L("ui.preview")).font(.headline)
                Group {
                    if scene == "unlock" {
                        Text(verbatim: lines.title).font(.system(size: 12)).foregroundStyle(.green)
                            .lineLimit(1).frame(width: 198).padding(.vertical, 8)
                    } else {
                        HStack(spacing: 14) {
                            Image(systemName: icon(scene)).font(.title).foregroundStyle(tint(scene))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                if source != "generic" && request != lines.title {
                                    Text(verbatim: request).font(.system(size: 10)).foregroundStyle(.gray)
                                }
                                Text(verbatim: lines.title).font(.system(size: 18, weight: .semibold))
                                HStack(spacing: 5) {
                                    Circle().fill(tint(scene)).frame(width: 4, height: 4)
                                    Text(verbatim: lines.message).font(.system(size: 11))
                                }
                            }.lineLimit(1).frame(width: 164, alignment: .leading)
                        }.foregroundStyle(.white).padding(.horizontal, 24).padding(.vertical, 14)
                    }
                }
                .background(.black, in: RoundedRectangle(cornerRadius: 26))
                .frame(maxWidth: .infinity).accessibilityElement(children: .combine)
                if !byRequest && scene == "scan" &&
                    (hudLabels["notchText." + source + ".title"] != nil || hudLabels["notchText." + source + ".message"] != nil) {
                    Text(L("notch.override")).font(.caption).foregroundStyle(.orange)
                }
                Text(L(scene == "unlock" ? "notch.standbyHelp" : "notch.priority"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(.vertical, 6)
            NotchTextField(state: key, field: "title", original: defaults.title).id(key + ".title")
            // The unlock screen shows one line only.
            if scene != "unlock" {
                NotchTextField(state: key, field: "message", original: defaults.message).id(key + ".message")
            }
            Toggle(L("ui.sync-preferences-via-icloud-drive"), isOn: $sync.enabled)
            Text(L("notch.syncHelp") + " · " + sync.status)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func icon(_ state: String) -> String {
        switch state {
        case "success", "waiting": return "checkmark.circle"
        case "failure", "mismatch", "attention", "dark", "unlock": return "lock"
        default: return "faceid"
        }
    }

    private func tint(_ state: String) -> Color {
        switch state {
        case "turn": return .white
        case "mismatch": return .red
        case "failure", "dark", "light": return .orange
        case "attention", "look", "blink", "peer": return .cyan
        default: return .green
        }
    }
}

private struct NotchTextField: View {
    @AppStorage private var text: String
    let field: String
    let original: String

    init(state: String, field: String, original: String) {
        self.field = field
        self.original = original
        _text = AppStorage(wrappedValue: "", "faceid.notchText." + state + "." + field)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(L("notch.field." + field)).fontWeight(.medium)
                Spacer()
                Text("\(text.count)/64 · \(text.utf8.count)/256 B").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button(L("notch.defaultText")) { text = "" }.disabled(text.isEmpty)
                    .accessibilityLabel(L("notch.field." + field) + " · " + L("notch.defaultText"))
            }
            TextField(L("notch.field." + field), text: Binding(get: { text }, set: { text = HUDText.bounded($0) }),
                      prompt: Text(verbatim: original))
                .labelsHidden().textFieldStyle(.roundedBorder)
            Text(L("notch.original") + " · " + original).font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 4)
    }
}

private struct UpdateControls: View {
    let controller: SPUStandardUpdaterController
    @State private var automaticChecks = false
    @State private var automaticDownloads = false
    @State private var canCheck = false
    @State private var lastCheck: Date?

    var body: some View {
        Toggle(L("set.update.auto"), isOn: Binding(get: { automaticChecks }, set: { enabled in
            controller.updater.automaticallyChecksForUpdates = enabled
            automaticChecks = controller.updater.automaticallyChecksForUpdates
        }))
        if controller.updater.allowsAutomaticUpdates {
            Toggle(L("settings.update.download"), isOn: Binding(get: { automaticDownloads }, set: { enabled in
                controller.updater.automaticallyDownloadsUpdates = enabled
                automaticDownloads = controller.updater.automaticallyDownloadsUpdates
            })).disabled(!automaticChecks)
        }
        if let lastCheck {
            LabeledContent(L("settings.update.last")) { Text(lastCheck.formatted(date: .abbreviated, time: .shortened)) }
        }
        Button(L("settings.update.check")) { controller.checkForUpdates(nil) }.disabled(!canCheck)
            .onReceive(controller.updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
            .onReceive(controller.updater.publisher(for: \.lastUpdateCheckDate)) { lastCheck = $0 }
            .onAppear {
                automaticChecks = controller.updater.automaticallyChecksForUpdates
                automaticDownloads = controller.updater.automaticallyDownloadsUpdates
            }
    }
}

private struct StandbyOptions: View {
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var monitor = RecognitionEnvironment.shared
    @State private var devices = Cameras.fixedDevices()

    var body: some View {
        Toggle(isOn: $settings.standby.alwaysOn) {
            SettingLabel(title: L("camera.always.title"), detail: L("camera.always.desc"))
        }
        Toggle(isOn: $settings.standby.enabled) {
            SettingLabel(title: L("camera.keepOnAC.title"), detail: L("camera.keepOnAC.desc"))
        }
        .disabled(settings.standby.alwaysOn)
        if settings.standby.enabled && !settings.standby.alwaysOn {
            ForEach($settings.standby.rules) { $rule in
                DisclosureGroup {
                    Picker(L("standby.power"), selection: $rule.filter.power) {
                        ForEach(CameraStandby.Power.allCases, id: \.self) { Text(L("standby." + $0.rawValue)).tag($0) }
                    }
                    Picker(L("set.behavior.camera"), selection: $rule.filter.target) {
                        ForEach(CameraStandby.Target.allCases, id: \.self) { Text(L("standby." + $0.rawValue)).tag($0) }
                    }
                    if rule.filter.target == .device {
                        Picker(L("standby.device"), selection: $rule.filter.deviceID) {
                            Text(L("standby.choose")).tag("")
                            if !rule.filter.deviceID.isEmpty && !devices.contains(where: { $0.uniqueID == rule.filter.deviceID }) {
                                Text(L("camera.disconnected")).tag(rule.filter.deviceID)
                            }
                            ForEach(devices, id: \.uniqueID) { device in
                                Text(device.localizedName + " · " + String(device.uniqueID.suffix(6))).tag(device.uniqueID)
                            }
                        }.onAppear { devices = Cameras.fixedDevices() }
                    } else if rule.filter.target == .name {
                        TextField(L("standby.name"), text: Binding(
                            get: { rule.filter.name }, set: { rule.filter.name = String($0.prefix(128)) }
                        ))
                    }
                    Picker(L("cond.location"), selection: $rule.place) {
                        Text(L("standby.everywhere")).tag(UUID?.none)
                        if let id = rule.place, !monitor.standbyPlaces.contains(where: { $0.id == id }) {
                            Text(L("standby.missing")).tag(Optional(id))
                        }
                        ForEach(monitor.standbyPlaces) { Text($0.name).tag(Optional($0.id)) }
                    }
                    if monitor.standbyPlaces.isEmpty { Text(L("standby.places")).font(.caption).foregroundStyle(.secondary) }
                    Picker("Mac", selection: $rule.mac) {
                        Text(L("standby.allMacs")).tag(UUID?.none)
                        Text(L("profiles.thisMac")).tag(Optional(monitor.macID))
                        ForEach(otherMacs(rule), id: \.self) { Text($0.uuidString).tag(Optional($0)) }
                    }
                    Button(L("ui.mugshot-remove"), role: .destructive) {
                        settings.standby.rules.removeAll { $0.id == rule.id }
                    }
                } label: {
                    Text(L("standby." + rule.filter.power.rawValue) + " · " + L("standby." + rule.filter.target.rawValue))
                }
            }
            Button(L("standby.add")) { settings.standby.rules.append(.init()) }
                .disabled(settings.standby.rules.count >= CameraStandby.limit)
            Text(L("standby.help")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func otherMacs(_ rule: CameraStandby.Rule) -> [UUID] {
        let ids = monitor.configuration.profiles.flatMap { $0.rules.macIDs ?? [] } + [rule.mac].compactMap { $0 }
        return Set(ids).subtracting([monitor.macID]).sorted { $0.uuidString < $1.uuidString }
    }
}


/// A local preview only. It never opens a camera, launches a HUD, or changes the opt-in.
private struct ScreenFillControls: View {
    @AppStorage("faceid.darkScreenFill") private var enabled = false
    @AppStorage("faceid.fillStyle") private var style = "notch"
    @AppStorage("faceid.fillSpeed") private var speed = 1.0
    @AppStorage("faceid.notchMotion") private var motion = "smooth"
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var start: Date?
    @State private var order = [0, 1, 2]
    private var simple: Bool { reduced || opaque || contrast == .increased || motion == "reduced" }
    private var rate: Double { speed.isFinite && (0.75...1.5).contains(speed) ? speed : 1 }
    private var effective: String { simple ? "fade" : style }

    var body: some View {
        Section {
            Toggle(isOn: $enabled) {
                Label {
                    SettingLabel(title: L("set.behavior.fill"), detail: L("set.behavior.fill.help"))
                } icon: {
                    Image(systemName: "sun.max.fill").foregroundStyle(.orange)
                }
            }
            HStack(spacing: 18) {
                TimelineView(.animation(paused: start == nil)) { tick in
                    illustration(elapsed: start.map { max(0, tick.date.timeIntervalSince($0)) })
                }
                .frame(width: 142, height: 86)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("ui.animation")).font(.headline)
                    Picker(L("ui.animation"), selection: simple ? .constant("fade") : $style) {
                        Text(L("fill.notch")).tag("notch")
                        Text(L("fill.curtain")).tag("curtain")
                        Text(L("fill.fade")).tag("fade")
                    }
                    .labelsHidden().pickerStyle(.segmented).disabled(simple)
                    HStack {
                        Slider(value: $speed, in: 0.75...1.5, step: 0.25) {
                            Text(L("notch.speed"))
                        }.labelsHidden().disabled(simple)
                        Text(simple ? "—" : String(format: "%.2f×", rate)).monospacedDigit()
                        Button { order.shuffle(); start = Date() } label: {
                            Label(L("ui.preview"), systemImage: "play.fill")
                        }
                    }
                }
            }.padding(.vertical, 4)
            .task(id: start) {
                guard start != nil else { return }
                try? await Task.sleep(for: .seconds(2.9))
                if !Task.isCancelled { start = nil }
            }
            .onChange(of: style) { _, _ in start = Date() }
            .onChange(of: speed) { _, _ in start = Date() }
            if simple { Text(L("fill.accessibility")).font(.caption).foregroundStyle(.secondary) }
        } footer: {
            Text(L("fill.displays"))
        }
    }

    private func illustration(elapsed: Double?) -> some View {
        let opening = simple ? 0.14 : 0.34 / rate
        let closing = simple ? 0.14 : 0.24 / rate
        let t = elapsed ?? opening
        let phase = t - opening
        let extent = max(0, min(1, t / opening, (1.96 + closing - phase) / closing))
        let fraction = 1 - pow(1 - extent, 3)
        let tones = [Color(red: 1, green: 0.86, blue: 0.62), Color(red: 0.76, green: 0.94, blue: 0.76),
                     Color(red: 0.63, green: 0.92, blue: 1)]
        let fade = effective == "fade"
        return ZStack(alignment: .top) {
            Color(white: 0.10)
            LinearGradient(colors: tones, startPoint: .leading, endPoint: .trailing)
                .overlay {
                    if elapsed != nil {
                        ForEach(0..<4, id: \.self) { i in
                            tones[order[i % 3]].opacity(max(0, min(1, (phase - Double(i) * 0.44) / 0.13)))
                        }
                    }
                }
                .overlay(Color(white: 0.92).opacity(elapsed == nil ? 0 : max(0, min(1, (phase - 1.76) / 0.13))))
                .opacity(0.8 * extent)
                .frame(width: effective == "notch" ? 36 + 106 * fraction : 142,
                       height: fade ? 86 : 10 + 76 * fraction)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            Capsule().fill(.black).frame(width: 38, height: 12).offset(y: -3)
        }
        .frame(width: 142, height: 86)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.secondary.opacity(0.4)))
    }
}
