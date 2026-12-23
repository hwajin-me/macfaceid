// faceid-hud — « Fusion », extension animée de l'encoche pour le scan Face ID.
//
// Affiche en haut de l'écran une pilule noire :
//   - état SCAN    : glyphe Face ID vert qui pulse + ligne de balayage
//   - état SUCCESS : morph animé vers un checkmark vert (cercle + coche tracés)
//   - état FAIL    : cadenas ambre + petit shake de l'icône
//
// Piloté par stdin (une commande par ligne) :
//   "SUCCESS" | "OK"  -> anime la validation puis se ferme
//   "FAIL"            -> anime l'échec puis se ferme
//   "QUIT" | EOF      -> ferme immédiatement
//   --preview         -> démo native sans caméra ni authentification
//
// Compilation :
//   Voir scripts/build-helpers.sh.
import AppKit
import QuartzCore
import Darwin

@_silgen_name("CGSessionCopyCurrentDictionary")
private func CGSessionCopyCurrentDictionary() -> CFDictionary?

private let requestedLockMode = CommandLine.arguments.contains("--lock")
private let standbyMode = requestedLockMode && CommandLine.arguments.contains("--standby")
private let hoverMode = standbyMode && CommandLine.arguments.contains("--hover")
// What asked for authentication ("System Settings: unlock", "sudo"), shown as the HUD title so a
// scan is never approved without saying what for. Printable, single line, bounded.
private let requestContext: String = {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--context"), i + 1 < args.count else { return "Mugshot" }
    let text = String(args[i + 1].unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64))
    return text.trimmingCharacters(in: .whitespaces).isEmpty ? "Mugshot" : text
}()
private let sessionIsLocked: Bool = {
    guard let values = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return values["CGSSessionScreenIsLocked"] as? Bool ?? false
}()
private let lockScreenMode = requestedLockMode || sessionIsLocked

/// Place une fenêtre dans un Space SkyLight visible au-dessus de loginwindow.
/// Un simple `NSWindow.Level` ne suffit pas : le lock screen vit dans un Space séparé.
/// Cette API est privée et volontairement limitée au HUD éphémère du mode verrouillé.
final class LockScreenSpaceBridge {
    typealias MainConnection = @convention(c) () -> Int32
    typealias SpaceCreate = @convention(c) (Int32, Int32, Int32) -> Int32
    typealias SpaceSetLevel = @convention(c) (Int32, Int32, Int32) -> Int32
    typealias ShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    typealias AddWindows = @convention(c) (Int32, Int32, CFArray, Int32) -> Int32

    private let library: UnsafeMutableRawPointer
    private let connection: Int32
    private let space: Int32
    private let addWindows: AddWindows

    init?() {
        guard let library = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight",
            RTLD_NOW
        ) else { return nil }
        guard let mainSymbol = dlsym(library, "SLSMainConnectionID"),
              let createSymbol = dlsym(library, "SLSSpaceCreate"),
              let levelSymbol = dlsym(library, "SLSSpaceSetAbsoluteLevel"),
              let showSymbol = dlsym(library, "SLSShowSpaces"),
              let addSymbol = dlsym(library, "SLSSpaceAddWindowsAndRemoveFromSpaces")
        else {
            dlclose(library)
            return nil
        }

        let main = unsafeBitCast(mainSymbol, to: MainConnection.self)
        let create = unsafeBitCast(createSymbol, to: SpaceCreate.self)
        let setLevel = unsafeBitCast(levelSymbol, to: SpaceSetLevel.self)
        let show = unsafeBitCast(showSymbol, to: ShowSpaces.self)
        let add = unsafeBitCast(addSymbol, to: AddWindows.self)

        let connection = main()
        let space = create(connection, 1, 0)
        guard connection != 0, space != 0 else {
            dlclose(library)
            return nil
        }

        // 400 = Notification Center at screen lock, donc au-dessus du Space 300 de
        // loginwindow sans utiliser les niveaux boot/VoiceOver plus privilégiés.
        _ = setLevel(connection, space, 400)
        _ = show(connection, [space] as CFArray)

        self.library = library
        self.connection = connection
        self.space = space
        self.addWindows = add
    }

    func attach(_ window: NSWindow) {
        _ = addWindows(connection, space, [window.windowNumber] as CFArray, 7)
    }

    deinit { dlclose(library) }
}

let hudLanguage: String = {
    let raw = (ProcessInfo.processInfo.environment["FACEID_LANG"] ?? Locale.preferredLanguages.first ?? "en")
        .replacingOccurrences(of: "_", with: "-").lowercased()
    if raw.hasPrefix("pt-br") { return "pt-BR" }
    if raw.hasPrefix("zh-hans") || raw == "zh" || raw.hasPrefix("zh-cn") || raw.hasPrefix("zh-sg") { return "zh-Hans" }
    let base = String(raw.split(separator: "-").first ?? "en")
    return ["en", "fr", "es", "de", "it", "nl", "ja", "ko", "ru"].contains(base) ? base : "en"
}()
let hudTranslations: [String: [String: String]] = [
    "Use password": ["es": "Usar contraseña", "de": "Passwort verwenden", "it": "Usa password", "pt-BR": "Usar senha", "nl": "Gebruik wachtwoord", "ja": "パスワードを使用", "zh-Hans": "使用密码", "ko": "암호 사용", "ru": "Использовать пароль"],
    "Unlock with Mugshot": ["es": "Desbloquear con Mugshot", "de": "Mit Mugshot entsperren", "it": "Sblocca con Mugshot", "pt-BR": "Desbloquear com Mugshot", "nl": "Ontgrendel met Mugshot", "ja": "Mugshotでロック解除", "zh-Hans": "使用 Mugshot 解锁", "ko": "Mugshot으로 잠금 해제", "ru": "Разблокировать с Mugshot"],
    "Looking for your face": ["es": "Buscando tu rostro", "de": "Gesicht wird gesucht", "it": "Ricerca del volto", "pt-BR": "Procurando seu rosto", "nl": "Gezicht zoeken", "ja": "顔を探しています", "zh-Hans": "正在查找你的面孔", "ko": "얼굴을 찾는 중", "ru": "Поиск лица"],
    "Approve on your other Mac": ["es": "Aprueba en tu otro Mac", "de": "Auf dem anderen Mac bestätigen", "it": "Approva sull’altro Mac", "pt-BR": "Aprove no seu outro Mac", "nl": "Keur goed op je andere Mac", "ja": "もう一方のMacで承認してください", "zh-Hans": "请在另一台 Mac 上批准", "ko": "다른 Mac에서 승인하세요", "ru": "Подтвердите на другом Mac"],
    "Check other Mac": ["es": "Revisa el otro Mac", "de": "Anderen Mac prüfen", "it": "Controlla l’altro Mac", "pt-BR": "Verifique o outro Mac", "nl": "Controleer de andere Mac", "ja": "もう一方のMacを確認", "zh-Hans": "查看另一台 Mac", "ko": "다른 Mac 확인", "ru": "Проверьте другой Mac"],
    "Face matched": ["es": "Rostro reconocido", "de": "Gesicht erkannt", "it": "Volto riconosciuto", "pt-BR": "Rosto reconhecido", "nl": "Gezicht herkend", "ja": "顔が一致しました", "zh-Hans": "面容匹配", "ko": "얼굴 일치", "ru": "Лицо распознано"],
    "Recognized": ["es": "Reconocido", "de": "Erkannt", "it": "Riconosciuto", "pt-BR": "Reconhecido", "nl": "Herkend", "ja": "認識しました", "zh-Hans": "已识别", "ko": "인식됨", "ru": "Распознано"],
    "Password": ["es": "Contraseña", "de": "Passwort", "it": "Password", "pt-BR": "Senha", "nl": "Wachtwoord", "ja": "パスワード", "zh-Hans": "密码", "ko": "암호", "ru": "Пароль"],
    "Scan failed": ["es": "Error al escanear", "de": "Scan fehlgeschlagen", "it": "Scansione non riuscita", "pt-BR": "Falha na leitura", "nl": "Scannen mislukt", "ja": "スキャン失敗", "zh-Hans": "扫描失败", "ko": "스캔 실패", "ru": "Ошибка сканирования"],
    "Use even lighting": ["es": "Usa luz uniforme", "de": "Gleichmäßig beleuchten", "it": "Usa luce uniforme", "pt-BR": "Use iluminação uniforme", "nl": "Zorg voor gelijkmatig licht", "ja": "均一な明るさにしてください", "zh-Hans": "请使用均匀的光线", "ko": "조명을 고르게 해주세요", "ru": "Обеспечьте ровное освещение"],
    "Turn your head slightly": ["es": "Gira un poco la cabeza", "de": "Kopf leicht drehen", "it": "Gira leggermente la testa", "pt-BR": "Vire um pouco a cabeça", "nl": "Draai uw hoofd iets", "ja": "顔を少し横に向けてください", "zh-Hans": "请稍微转头", "ko": "고개를 살짝 돌리세요", "ru": "Слегка поверните голову"],
    "Blink once": ["ko": "한 번 깜빡이세요", "ja": "一度まばたきしてください", "zh-Hans": "请眨眼一次", "de": "Einmal blinzeln", "es": "Parpadea una vez", "it": "Sbatti le palpebre", "pt-BR": "Pisque uma vez", "nl": "Knipper één keer", "ru": "Моргните один раз"],
    "Look at camera": ["es": "Mira a la cámara", "de": "In die Kamera sehen", "it": "Guarda la fotocamera", "pt-BR": "Olhe para a câmera", "nl": "Kijk naar de camera", "ja": "カメラを見てください", "zh-Hans": "请看向摄像头", "ko": "카메라를 바라보세요", "ru": "Посмотрите в камеру"],
    "No match": ["es": "Sin coincidencia", "de": "Keine Übereinstimmung", "it": "Nessuna corrispondenza", "pt-BR": "Sem correspondência", "nl": "Geen overeenkomst", "ja": "一致しません", "zh-Hans": "面容不匹配", "ko": "일치하지 않음", "ru": "Нет совпадения"],
    "Check gaze": ["es": "Revisa tu mirada", "de": "Blickrichtung prüfen", "it": "Controlla lo sguardo", "pt-BR": "Verifique o olhar", "nl": "Controleer je blik", "ja": "視線を確認", "zh-Hans": "请调整视线", "ko": "시선을 확인하세요", "ru": "Проверьте направление взгляда"],
    "Check lighting": ["es": "Revisa la iluminación", "de": "Beleuchtung prüfen", "it": "Controlla la luce", "pt-BR": "Verifique a iluminação", "nl": "Controleer de verlichting", "ja": "明るさを確認", "zh-Hans": "请检查光线", "ko": "조명을 확인하세요", "ru": "Проверьте освещение"]
]
func T(_ en: String, _ fr: String) -> String {
    if hudLanguage == "fr" { return fr }
    return hudTranslations[en]?[hudLanguage] ?? en
}

// ---------- couleurs et proportions de la variante Fusion ----------
let GREEN = NSColor(calibratedRed: 0.525, green: 0.910, blue: 0.541, alpha: 1)
let AMBER = NSColor(calibratedRed: 0.898, green: 0.737, blue: 0.510, alpha: 1)
let ICON: CGFloat = 64
let previewMode = CommandLine.arguments.contains("--preview")

// Each HUD process reads the latest local choices without restarting recognition.
private let preferences = UserDefaults(suiteName: "us.myong.mugshot")
private func option(_ flag: String, key: String) -> String? {
    let args = CommandLine.arguments
    if previewMode, let index = args.firstIndex(of: flag), index + 1 < args.count {
        return args[index + 1]
    }
    return preferences?.string(forKey: key)
}
private let notchScale: CGFloat = {
    switch option("--size", key: "faceid.notchSize") {
    case "compact": return 0.84
    case "large": return 1.18
    default: return 1
    }
}()
private let notchStyle = option("--style", key: "faceid.notchStyle") ?? "fusion"
private let iconChoice = option("--icon", key: "faceid.notchIcon") ?? "theme"
private let animationSpeed: Double = {
    guard let value = option("--speed", key: "faceid.notchSpeed").flatMap(Double.init),
          value.isFinite, (0.75...2).contains(value) else { return 1 }
    return value
}()
private func customText(_ state: String, _ field: String, _ fallback: String) -> String {
    guard let raw = preferences?.string(forKey: "faceid.notchText." + state + "." + field) else { return fallback }
    let value = String(raw.prefix(64)).components(separatedBy: .newlines).joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? fallback : value
}
private func effectTint(_ key: String, fallback: NSColor) -> NSColor {
    guard let hex = preferences?.string(forKey: "faceid." + key), hex.count == 6,
          let rgb = UInt32(hex, radix: 16) else { return fallback }
    return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                   blue: CGFloat(rgb & 255) / 255, alpha: 1)
}
private func effectValue(_ key: String, range: ClosedRange<Double>, fallback: Double) -> Double {
    guard let value = preferences?.object(forKey: "faceid." + key) as? Double,
          value.isFinite, range.contains(value) else { return fallback }
    return value
}
private let glowRadius = CGFloat(effectValue("notchGlowRadius", range: 0...40, fallback: 16))
private let glowBrightness = Float(effectValue("notchGlowBrightness", range: 0...1, fallback: 0.85))
private let motion = option("--motion", key: "faceid.notchMotion")

/// Les dimensions sont en points. L'encoche vient des zones sûres du véritable
/// écran, pas d'une largeur supposée ni de visibleFrame (qui dépend du Dock).
struct IslandGeometry {
    let screenFrame: CGRect
    let visibleFrame: CGRect
    let notch: CGRect?

    init(frame: CGRect, visibleFrame: CGRect, safeTop: CGFloat,
         leftArea: CGRect?, rightArea: CGRect?) {
        screenFrame = frame
        self.visibleFrame = visibleFrame
        if safeTop > 0, let left = leftArea, let right = rightArea,
           right.minX > left.maxX {
            notch = CGRect(x: left.maxX, y: frame.maxY - safeTop,
                           width: right.minX - left.maxX, height: safeTop + 2)
        } else {
            notch = nil
        }
    }

    init(screen: NSScreen) {
        self.init(frame: screen.frame, visibleFrame: screen.visibleFrame,
                  safeTop: screen.safeAreaInsets.top,
                  leftArea: screen.auxiliaryTopLeftArea,
                  rightArea: screen.auxiliaryTopRightArea)
    }

    var width: CGFloat { max(296 * notchScale, (notch?.width ?? 0) + 32) }
    var attachmentHeight: CGFloat { notch?.height ?? 0 }
    var canvasSize: CGSize { CGSize(width: width + 36, height: attachmentHeight + 112 * notchScale + 14) }
    var centerX: CGFloat { canvasSize.width / 2 }
    var windowFrame: CGRect {
        let center = notch?.midX ?? visibleFrame.midX
        let top = notch != nil ? screenFrame.maxY + 2 : visibleFrame.maxY
        return CGRect(x: center - canvasSize.width / 2,
                      y: top - canvasSize.height,
                      width: canvasSize.width, height: canvasSize.height)
    }
    var closedWidth: CGFloat { notch?.width ?? 112 }
    var closedBodyHeight: CGFloat { notch != nil ? 0 : 16 }

    /// Le fond rejoint le bord supérieur sur toute sa largeur. Seuls les coins
    /// inférieurs sont arrondis ; le contenu reste sous la caméra physique.
    /// La même suite de segments permet de passer de l'encoche à la pastille.
    func path(width bodyWidth: CGFloat, bodyHeight: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let left = centerX - bodyWidth / 2, right = centerX + bodyWidth / 2
        guard let notch else {
            path.addRoundedRect(in: CGRect(x: left, y: 0, width: bodyWidth,
                                           height: bodyHeight),
                                cornerWidth: min(30, bodyHeight / 2),
                                cornerHeight: min(30, bodyHeight / 2))
            return path
        }
        let bottom = notch.height + bodyHeight
        let radius = min(bottom / 2, 12 + 18 * min(1, max(0, bodyHeight / 96)))
        path.move(to: CGPoint(x: left, y: 0))
        path.addLine(to: CGPoint(x: right, y: 0))
        path.addLine(to: CGPoint(x: right, y: bottom - radius))
        path.addQuadCurve(to: CGPoint(x: right - radius, y: bottom),
                          control: CGPoint(x: right, y: bottom))
        path.addLine(to: CGPoint(x: left + radius, y: bottom))
        path.addQuadCurve(to: CGPoint(x: left, y: bottom - radius),
                          control: CGPoint(x: left, y: bottom))
        path.closeSubpath()
        return path
    }

    /// Core Animation sur macOS utilise ici un repère à origine basse. Le dessin
    /// reste décrit depuis l'encoche ; seuls ses points sont convertis.
    func layerPath(width: CGFloat, bodyHeight: CGFloat) -> CGPath {
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                     tx: 0, ty: canvasSize.height)
        return path(width: width, bodyHeight: bodyHeight).copy(using: &flip)!
    }
}

final class IslandWindow: NSWindow {
    // AppKit normally constrains a window to the visible area below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Le clic et l'action VoiceOver annulent le scan sans réclamer le focus.
final class ClickView: NSView {
    var onClick: (() -> Void)?
    var containsPoint: ((CGPoint) -> Bool)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard containsPoint?(local) ?? true else { return nil }
        return super.hitTest(point)
    }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

final class StandbyView: NSView {
    let target: CGRect
    var onScan: (() -> Void)?
    private var tracking: NSTrackingArea?
    private var dwell: DispatchWorkItem?
    private var hover = FusionHoverState()

    init(frame: CGRect, target: CGRect) {
        self.target = target
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        target.contains(convert(point, from: superview)) ? self : nil
    }
    override func mouseDown(with event: NSEvent) { onScan?() }
    override func accessibilityPerformPress() -> Bool { onScan?(); return true }

    private var pointerInside: Bool {
        guard let window else { return false }
        return target.contains(convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        resetHover()
        guard hoverMode else { return }
        let area = NSTrackingArea(rect: target, options: [.activeAlways, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    func resetHover() {
        dwell?.cancel()
        hover.reset(pointerInside: pointerInside)
    }

    override func mouseEntered(with event: NSEvent) {
        guard hover.enter() else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pointerInside, self.window?.isVisible == true else { return }
            self.onScan?()
        }
        dwell = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    override func mouseExited(with event: NSEvent) {
        dwell?.cancel()
        hover.exit()
    }
}

final class HUD: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var clickView: ClickView!
    var geometry: IslandGeometry!
    var root: CALayer!
    var pill: CAShapeLayer!
    var content: CALayer!
    var iconBox: CALayer!
    var faceLayer: CALayer!
    var scanLine: CALayer!
    var eyes = [CAShapeLayer]()
    var circle: CAShapeLayer!
    var mark: CAShapeLayer!
    var label: CATextLayer!
    var subtitle: CATextLayer!
    var statusDot: CALayer!
    var done = false
    var dismissing = false
    var reduceMotion = motion == "reduced" || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    var commandBuffer = Data()
    var lockScreenSpace: LockScreenSpaceBridge?
    var standbyView: StandbyView?
    var screenScale: CGFloat = 0
    private let standbyBodyHeight: CGFloat = 30 * notchScale

    func applicationDidFinishLaunching(_ n: Notification) {
        if requestedLockMode {
            NotificationCenter.default.addObserver(
                self, selector: #selector(displayChanged),
                name: NSApplication.didChangeScreenParametersNotification, object: nil)
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(displayChanged),
                name: NSWorkspace.screensDidWakeNotification, object: nil)
        }
        if let screen = selectedScreen() {
            present(on: screen)
        } else if !standbyMode {
            quit()
            return
        }
        if previewMode && !standbyMode {
            let state = option("--state", key: "faceid.previewState")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                switch state {
                case "warning":
                    self?.command("LIGHT")
                    self?.quit(after: 2)
                case "error": self?.command("MISMATCH")
                default: self?.succeed()
                }
            }
        } else if !previewMode {
            listenStdin()
        }
        if !standbyMode || previewMode {
            // Safety net only: outlive the engine's own scan budget (FACEID_TIMEOUT).
            let budget = Double(ProcessInfo.processInfo.environment["FACEID_TIMEOUT"] ?? "") ?? 8
            let lifetime = max(20, min(budget, 120) + 12)
            quit(after: lifetime)
        }
    }

    private func frame(for geometry: IslandGeometry) -> CGRect {
        guard standbyMode else { return geometry.windowFrame }
        let width = standbyWidth(geometry)
        let height = geometry.attachmentHeight + standbyBodyHeight
        return CGRect(x: geometry.windowFrame.midX - width / 2, y: geometry.windowFrame.maxY - height,
                      width: width, height: height)
    }

    private func standbyWidth(_ geometry: IslandGeometry) -> CGFloat { max(198 * notchScale, geometry.closedWidth + 32) }

    private func present(on screen: NSScreen) {
        geometry = IslandGeometry(screen: screen)
        window = IslandWindow(contentRect: frame(for: geometry),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = "Mugshot Face ID"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        window.ignoresMouseEvents = false
        // L'ombre suit le contour animé, plutôt que le rectangle de la fenêtre.
        window.hasShadow = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        configureContents(on: screen)
        window.setFrame(frame(for: geometry), display: false)
        window.orderFrontRegardless()
        standbyView?.resetHover()

        if lockScreenMode && !previewMode {
            lockScreenSpace = LockScreenSpaceBridge()
            lockScreenSpace?.attach(window)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
                guard let self, !self.dismissing, self.selectedScreen() != nil else { return }
                self.lockScreenSpace?.attach(self.window)
                self.window.orderFrontRegardless()
            }
        }
    }

    private func selectedScreen() -> NSScreen? {
        if requestedLockMode {
            let preference = ProcessInfo.processInfo.environment[FusionDisplay.preferenceKey] ?? FusionDisplay.automatic
            return FusionDisplay.screen(preference: preference)
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    @objc private func displayChanged() {
        guard let screen = selectedScreen() else {
            standbyView?.resetHover()
            window?.orderOut(nil)
            return
        }
        guard let window else { present(on: screen); return }
        let next = IslandGeometry(screen: screen)
        let layoutChanged = next.windowFrame != geometry.windowFrame || next.notch != geometry.notch
            || screen.backingScaleFactor != screenScale
        if layoutChanged {
            standbyView?.resetHover()
            if done {
                // Finish the current animation at the new location without restarting the scan.
                let center = next.windowFrame.midX
                let frame = window.frame
                window.setFrameOrigin(CGPoint(x: center - frame.width / 2, y: next.windowFrame.maxY - frame.height))
            } else {
                geometry = next
                window.setFrame(frame(for: geometry), display: false)
                configureContents(on: screen)
            }
            lockScreenSpace?.attach(window)
        }
        if layoutChanged || !window.isVisible {
            window.orderFrontRegardless()
            standbyView?.resetHover()
        }
    }

    private func configureContents(on screen: NSScreen) {
        screenScale = screen.backingScaleFactor
        if standbyMode { configureStandby(); return }
        clickView = ClickView(frame: CGRect(origin: .zero, size: geometry.canvasSize))
        clickView.onClick = { [weak self] in self?.cancel() }
        clickView.containsPoint = { [weak self] point in
            guard let self, !self.dismissing else { return false }
            return (self.pill.presentation()?.path ?? self.pill.path)?.contains(point) ?? false
        }
        clickView.setAccessibilityElement(true)
        clickView.setAccessibilityRole(.button)
        clickView.setAccessibilityLabel("Face ID")
        clickView.setAccessibilityValue("\(requestContext == "Mugshot" ? "Face ID" : requestContext). \(T("Looking for your face", "Recherche du visage"))")
        clickView.setAccessibilityHelp(T("Use password", "Utiliser le mot de passe"))
        clickView.wantsLayer = true
        window.contentView = clickView
        buildLayers(in: clickView.layer!, scale: screenScale)
        appear()
        startScanning()
    }

    private func configureStandby() {
        let width = standbyWidth(geometry)
        let height = standbyBodyHeight + geometry.attachmentHeight
        let title = T("Unlock with Mugshot", "Déverrouiller avec Mugshot")
        let target = CGRect(x: 0, y: 0, width: width, height: standbyBodyHeight)
        let view = StandbyView(frame: CGRect(x: 0, y: 0, width: width, height: height), target: target)
        view.onScan = { [weak self] in self?.requestScan() }
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel(title)
        view.wantsLayer = true
        window.contentView = view
        standbyView = view

        let background = CAShapeLayer()
        background.frame = CGRect(x: width / 2 - geometry.centerX, y: height - geometry.canvasSize.height,
                                  width: geometry.canvasSize.width, height: geometry.canvasSize.height)
        background.path = geometry.layerPath(width: width, bodyHeight: standbyBodyHeight)
        background.fillColor = NSColor.black.cgColor
        view.layer?.addSublayer(background)

        let text = CATextLayer()
        text.string = title
        text.alignmentMode = .center
        text.foregroundColor = GREEN.cgColor
        let fontSize = max(12, 12 * notchScale)
        text.fontSize = fontSize
        text.contentsScale = screenScale
        text.frame = CGRect(x: target.minX, y: target.midY - fontSize * 2 / 3, width: target.width, height: fontSize * 4 / 3)
        view.layer?.addSublayer(text)
    }

    private func requestScan() {
        guard !done else { return }
        done = true
        if !previewMode { FileHandle.standardOutput.write(Data("SCAN\n".utf8)) }
        quit()
    }

    func buildLayers(in host: CALayer, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root = CALayer()
        root.frame = host.bounds
        root.contentsScale = scale
        root.speed = reduceMotion ? 1 : Float(animationSpeed) * (motion == "quick" ? 1.45 : 1)
        host.addSublayer(root)

        pill = CAShapeLayer()
        pill.frame = root.bounds
        pill.fillColor = NSColor.black.cgColor
        pill.path = geometry.layerPath(width: geometry.closedWidth,
                                  bodyHeight: geometry.closedBodyHeight)
        pill.shadowColor = NSColor.black.cgColor
        pill.shadowOpacity = 0.24
        pill.shadowRadius = 10
        pill.shadowOffset = CGSize(width: 0, height: -7)
        pill.shadowPath = pill.path
        pill.contentsScale = scale
        pill.opacity = geometry.notch != nil ? 1 : 0
        root.addSublayer(pill)

        content = CALayer()
        content.frame = root.bounds
        content.opacity = 0
        root.addSublayer(content)
        let left = geometry.centerX - 148 + 24
        let top = geometry.canvasSize.height - geometry.attachmentHeight
        // Scale around the lower edge of the physical notch, keeping it unobstructed.
        content.anchorPoint = CGPoint(x: 0.5, y: top / root.bounds.height)
        content.position = CGPoint(x: geometry.centerX, y: top)
        content.setAffineTransform(CGAffineTransform(scaleX: notchScale, y: notchScale))
        iconBox = CALayer()
        iconBox.frame = CGRect(x: left, y: top - 24 - ICON, width: ICON, height: ICON)
        content.addSublayer(iconBox)

        faceLayer = CALayer()
        faceLayer.frame = iconBox.bounds
        faceLayer.contentsGravity = .resizeAspect
        faceLayer.contentsScale = scale
        // A vector glyph stays sharp on both Retina and external displays.
        func line(_ path: CGPath, width: CGFloat = 2.6) -> CAShapeLayer {
            let layer = CAShapeLayer()
            layer.frame = faceLayer.bounds
            layer.contentsScale = scale
            layer.path = path
            layer.fillColor = nil
            layer.strokeColor = GREEN.cgColor
            layer.lineWidth = width
            layer.lineCap = .round
            layer.lineJoin = .round
            faceLayer.addSublayer(layer)
            return layer
        }
        let corners = CGMutablePath()
        for x in [CGFloat(1), -1] {
            for y in [CGFloat(1), -1] {
                func point(_ a: CGFloat, _ b: CGFloat) -> CGPoint {
                    CGPoint(x: 32 + x * a, y: 32 + y * b)
                }
                corners.move(to: point(12, 23))
                corners.addLine(to: point(16, 23))
                corners.addQuadCurve(to: point(23, 16), control: point(23, 23))
                corners.addLine(to: point(23, 12))
            }
        }
        _ = line(corners)
        eyes = [22, 42].map { x in
            let eye = line(CGPath(roundedRect: CGRect(x: -1, y: -3, width: 2, height: 6),
                                  cornerWidth: 1, cornerHeight: 1, transform: nil), width: 1.2)
            eye.bounds = CGRect(x: -2, y: -4, width: 4, height: 8)
            eye.position = CGPoint(x: x, y: 39)
            eye.fillColor = GREEN.cgColor
            return eye
        }
        let expression = CGMutablePath()
        expression.move(to: CGPoint(x: 33, y: 38))
        expression.addLine(to: CGPoint(x: 33, y: 31))
        expression.addQuadCurve(to: CGPoint(x: 30, y: 29), control: CGPoint(x: 33, y: 29))
        expression.move(to: CGPoint(x: 23, y: 23))
        expression.addQuadCurve(to: CGPoint(x: 41, y: 23), control: CGPoint(x: 32, y: 15))
        _ = line(expression, width: 2.3)
        let symbols = ["face": "person.crop.circle", "shield": "checkmark.shield",
                       "focus": "viewfinder", "iris": "eye"]
        let icon = symbols[iconChoice] ?? (["faceid", "ice"].contains(notchStyle) ? "faceid" : nil)
        if let icon,
           let symbol = NSImage(systemSymbolName: icon, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: ICON * scale, weight: .regular)
                .applying(.init(paletteColors: [notchStyle == "ice" ? .systemCyan : GREEN]))) {
            faceLayer.sublayers = nil
            eyes.removeAll()
            faceLayer.contents = symbol.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        iconBox.addSublayer(faceLayer)

        let gradient = CAGradientLayer()
        gradient.frame = CGRect(x: 7, y: 9, width: ICON - 14, height: 2)
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.colors = [NSColor.clear.cgColor, GREEN.cgColor, NSColor.clear.cgColor]
        gradient.shadowColor = GREEN.cgColor
        gradient.shadowOpacity = 0.35
        gradient.shadowRadius = 4
        scanLine = gradient
        iconBox.addSublayer(scanLine)

        circle = CAShapeLayer()
        circle.frame = iconBox.bounds
        circle.path = CGPath(ellipseIn: iconBox.bounds.insetBy(dx: 8, dy: 8), transform: nil)
        circle.fillColor = NSColor.clear.cgColor
        circle.strokeColor = GREEN.cgColor
        circle.lineWidth = 2.8
        circle.lineCap = .round
        circle.strokeEnd = 0
        circle.opacity = 0
        iconBox.addSublayer(circle)

        mark = CAShapeLayer()
        mark.frame = iconBox.bounds
        mark.path = checkPath()
        mark.fillColor = NSColor.clear.cgColor
        mark.strokeColor = GREEN.cgColor
        mark.lineWidth = 3
        mark.lineCap = .round
        mark.lineJoin = .round
        mark.strokeEnd = 0
        mark.opacity = 0
        iconBox.addSublayer(mark)

        let textX = left + ICON + 20
        let textWidth = geometry.centerX + 148 - 24 - textX
        label = textLayer(customText("scan", "title", requestContext == "Mugshot" ? "Face ID" : requestContext), size: 18, weight: .semibold,
                          frame: CGRect(x: textX, y: top - 36 - 24, width: textWidth, height: 24),
                          color: .white, scale: scale)
        subtitle = textLayer(customText("scan", "message", T("Looking for your face", "Recherche du visage")),
                             size: 11, weight: .regular,
                             frame: CGRect(x: textX + 9, y: top - 64 - 17,
                                           width: textWidth - 9, height: 17),
                             color: NSColor(white: 0.72, alpha: 1), scale: scale)
        statusDot = CALayer()
        statusDot.frame = CGRect(x: textX, y: top - 70 - 4, width: 4, height: 4)
        statusDot.backgroundColor = GREEN.cgColor
        statusDot.cornerRadius = 2
        content.addSublayer(statusDot)
        if notchStyle == "glow" || notchStyle == "ice" {
            let tint = notchStyle == "ice" ? NSColor.systemCyan : GREEN
            pill.strokeColor = effectTint("notchBorderColor", fallback: tint).withAlphaComponent(0.8).cgColor
            pill.lineWidth = 1.5
            pill.shadowColor = effectTint("notchGlowColor", fallback: tint).cgColor
            pill.shadowOpacity = glowBrightness
            pill.shadowRadius = glowRadius
            pill.shadowOffset = .zero
            iconBox.shadowColor = tint.cgColor
            iconBox.shadowOpacity = 0.65
            iconBox.shadowRadius = 8
        }
        CATransaction.commit()
    }

    func textLayer(_ text: String, size: CGFloat, weight: NSFont.Weight,
                   frame: CGRect, color: NSColor, scale: CGFloat) -> CATextLayer {
        let layer = CATextLayer()
        layer.frame = frame
        layer.string = text
        layer.font = NSFont.systemFont(ofSize: size, weight: weight)
        layer.fontSize = size
        layer.foregroundColor = color.cgColor
        layer.alignmentMode = .left
        layer.contentsScale = scale
        layer.truncationMode = .end
        content.addSublayer(layer)
        return layer
    }

    func checkPath() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: ICON * 27 / 88, y: ICON * 44 / 88))
        path.addLine(to: CGPoint(x: ICON * 39 / 88, y: ICON * 56 / 88))
        path.addLine(to: CGPoint(x: ICON * 62 / 88, y: ICON * 31 / 88))
        return iconCoordinates(path)
    }

    func lockPath() -> CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 23, y: 29))
        path.addLine(to: CGPoint(x: 23, y: 22))
        path.addCurve(to: CGPoint(x: 41, y: 22),
                      control1: CGPoint(x: 23, y: 9), control2: CGPoint(x: 41, y: 9))
        path.addLine(to: CGPoint(x: 41, y: 29))
        path.move(to: CGPoint(x: 18, y: 29))
        path.addLine(to: CGPoint(x: 46, y: 29))
        path.addLine(to: CGPoint(x: 46, y: 51))
        path.addLine(to: CGPoint(x: 18, y: 51))
        path.closeSubpath()
        path.move(to: CGPoint(x: 32, y: 37))
        path.addLine(to: CGPoint(x: 32, y: 43))
        return iconCoordinates(path)
    }

    func iconCoordinates(_ path: CGPath) -> CGPath {
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: ICON)
        return path.copy(using: &flip)!
    }

    // ---------- animations ancrées à l'encoche ----------
    func appear() {
        morph(width: geometry.width, bodyHeight: 112 * notchScale, duration: 0.16)
        fade(pill, to: 1, duration: 0.18)
        let resting = content.position
        moveContent(to: resting, from: CGPoint(x: resting.x, y: resting.y + 9))
        fade(content, to: 1, duration: reduceMotion ? 0.12 : 0.16, delay: reduceMotion ? 0 : 0.04)
    }

    /// Un ressort presque amorti donne un déploiement souple. Le bord supérieur
    /// reste collé au haut de l'écran pendant tout le changement de contour.
    func morph(width: CGFloat, bodyHeight: CGFloat, duration: CFTimeInterval) {
        let from = pill.presentation()?.path ?? pill.path!
        let bounds = from.boundingBoxOfPath
        let initialWidth = bounds.width
        let initialHeight = bounds.height - geometry.attachmentHeight
        let target = geometry.layerPath(width: width, bodyHeight: bodyHeight)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.path = target
        pill.shadowPath = target
        CATransaction.commit()
        guard !reduceMotion else { pill.removeAllAnimations(); return }

        let animation = CAKeyframeAnimation(keyPath: "path")
        var paths: [CGPath] = [from]
        let samples = 60
        for sample in 1...samples {
            let t = Double(sample) / Double(samples)
            let time = t * 0.62
            let spring = 1 - exp(-13.5 * time) * (cos(5.27 * time) + 13.5 / 5.27 * sin(5.27 * time))
            let progress = CGFloat(sample == samples ? 1 : spring)
            paths.append(geometry.layerPath(width: max(geometry.closedWidth,
                                                 initialWidth + (width - initialWidth) * progress),
                                       bodyHeight: max(geometry.closedBodyHeight,
                                                       initialHeight + (bodyHeight - initialHeight) * progress)))
        }
        animation.values = paths
        animation.duration = duration
        animation.calculationMode = .linear
        pill.add(animation, forKey: "morph")
        let shadow = animation.copy() as! CAKeyframeAnimation
        shadow.keyPath = "shadowPath"
        pill.add(shadow, forKey: "shadowMorph")
    }

    func moveContent(to target: CGPoint, from initial: CGPoint? = nil) {
        let from = initial ?? content.presentation()?.position ?? content.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.position = target
        CATransaction.commit()
        guard !reduceMotion else { content.removeAnimation(forKey: "move"); return }
        let animation = CASpringAnimation(keyPath: "position")
        animation.fromValue = NSValue(point: from)
        animation.toValue = NSValue(point: target)
        animation.mass = 1
        animation.stiffness = 210
        animation.damping = 27
        animation.duration = animation.settlingDuration
        content.add(animation, forKey: "move")
    }

    func startScanning() {
        guard !reduceMotion else { scanLine.opacity = 0; return }
        let scan = CABasicAnimation(keyPath: "position.y")
        scan.fromValue = 10
        scan.toValue = ICON - 10
        scan.duration = 0.78
        let blink = CAKeyframeAnimation(keyPath: "transform.scale.y")
        blink.values = [1, 1, 0.12, 1, 1]
        blink.keyTimes = [0, 0.42, 0.46, 0.50, 1]
        blink.duration = 2.4
        blink.repeatCount = .infinity
        // "Quick" speeds up opening, results and closing, not this endless loop.
        let pace = 1 / root.speed
        scan.speed = pace
        blink.speed = pace
        eyes.forEach { $0.add(blink, forKey: "blink") }
        scan.autoreverses = true
        scan.repeatCount = .infinity
        scan.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        scanLine.add(scan, forKey: "scan")
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.78
        pulse.toValue = 1
        pulse.duration = 1.1
        pulse.speed = pace
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        faceLayer.add(pulse, forKey: "pulse")
        statusDot.add(pulse, forKey: "pulse")
    }

    func stopScanning() {
        eyes.forEach { $0.removeAllAnimations() }
        scanLine.removeAllAnimations()
        scanLine.opacity = 0
        faceLayer.removeAnimation(forKey: "pulse")
        statusDot.removeAnimation(forKey: "pulse")
    }

    private func eventAppearance(_ state: String, color: NSColor) {
        let style = option("--event-style", key: "faceid." + state + "Style")
            ?? (state == "warning" ? "outline" : state == "error" ? "glow" : "standard")
        let effect = option("--event-motion", key: "faceid." + state + "Motion")
            ?? (state == "warning" ? "pulse" : state == "error" ? "shake" : "bounce")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pill.strokeColor = effectTint("notchBorderColor", fallback: color).cgColor
        pill.lineWidth = style == "standard" ? 0 : 1.5
        pill.shadowColor = effectTint("notchGlowColor", fallback: color).cgColor
        pill.shadowRadius = glowRadius
        pill.shadowOffset = .zero
        pill.shadowOpacity = style == "glow" ? glowBrightness : 0
        iconBox.shadowOpacity = 0
        iconBox.removeAnimation(forKey: "event")
        CATransaction.commit()
        guard !reduceMotion, effect != "still" else { return }
        let animation = CAKeyframeAnimation(keyPath: effect == "shake" ? "transform.translation.x" :
            effect == "pulse" ? "opacity" : effect == "lift" ? "transform.translation.y" : "transform.scale")
        switch effect {
        case "shake": animation.values = [0, -3, 3, -2, 2, 0]
        case "bounce": animation.values = [0.84, 1.09, 0.98, 1]
        case "pulse": animation.values = [1, 0.42, 1]
        case "lift": animation.values = [0, 5, 2, 0]
        default: return
        }
        animation.duration = effect == "pulse" ? 0.56 : 0.36
        iconBox.add(animation, forKey: "event")
    }

    private func restoreScanAppearance() {
        let glow = notchStyle == "ice" || notchStyle == "glow"
        let color = notchStyle == "ice" ? NSColor.systemCyan : GREEN
        pill.strokeColor = effectTint("notchBorderColor", fallback: color).withAlphaComponent(0.8).cgColor
        pill.lineWidth = glow ? 1.5 : 0
        pill.shadowColor = effectTint("notchGlowColor", fallback: color).cgColor
        pill.shadowOpacity = glow ? glowBrightness : 0
        iconBox.shadowOpacity = glow ? 0.65 : 0
        iconBox.removeAnimation(forKey: "event")
    }

    func succeed() {
        guard !done else { return }
        done = true
        stopScanning()
        let waiting = !lockScreenMode && ProcessInfo.processInfo.environment["FACEID_PEER_REQUIRED"] == "1"
        let detail = waiting ? T("Check other Mac", "Vérifiez l’autre Mac") : T("Face matched", "Visage reconnu")
        setStateText("success", title: T("Recognized", "Reconnu"), detail: detail, color: GREEN)
        fade(faceLayer, to: 0, duration: 0.18)
        fade(circle, to: 1, duration: 0.12)
        fade(mark, to: 1, duration: 0.12)
        eventAppearance("success", color: GREEN)
        stroke(circle, duration: 0.26)
        stroke(mark, duration: 0.20, delay: 0.10)
        compact()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in self?.dismiss() }
    }

    func showPassword(_ detail: String, color: NSColor = AMBER) {
        stopScanning()
        setStateText("failure", title: T("Password", "Mot de passe"), detail: detail, color: color)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mark.path = lockPath()
        mark.strokeColor = color.cgColor
        mark.lineWidth = 2.4
        CATransaction.commit()
        fade(faceLayer, to: 0, duration: 0.16)
        fade(mark, to: 1, duration: 0.12)
        stroke(mark, duration: 0.28)
    }

    func failed(_ detail: String = T("Scan failed", "Échec du scan"), color: NSColor = .systemOrange) {
        guard !done else { return }
        done = true
        showPassword(detail, color: color)
        eventAppearance("error", color: color)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.dismiss() }
    }

    func setStateText(_ state: String, title: String, detail: String, color: NSColor) {
        setText(customText(state, "title", title), detail: customText(state, "message", detail), color: color)
    }

    func setText(_ title: String, detail: String, color: NSColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        label.string = title
        subtitle.string = detail
        subtitle.foregroundColor = color.withAlphaComponent(0.94).cgColor
        statusDot.backgroundColor = color.cgColor
        CATransaction.commit()
        clickView?.setAccessibilityValue("\(title). \(detail)")
        // VoiceOver says what to do during the scan, not only when someone looks for the HUD.
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "\(title). \(detail)", .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    func compact() {
        morph(width: max(geometry.closedWidth + 20, geometry.width - 20 * notchScale),
              bodyHeight: 94 * notchScale, duration: 0.32)
        let center = CGPoint(x: root.bounds.midX, y: root.bounds.maxY - geometry.attachmentHeight + 9 * notchScale)
        moveContent(to: center)
    }

    func stroke(_ layer: CAShapeLayer, duration: CFTimeInterval, delay: CFTimeInterval = 0) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.strokeEnd = 1
        CATransaction.commit()
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = reduceMotion ? 0.1 : duration
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + (reduceMotion ? 0 : delay)
        animation.fillMode = .backwards
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: "stroke")
    }

    func fade(_ layer: CALayer, to value: Float, duration: CFTimeInterval,
              delay: CFTimeInterval = 0) {
        if reduceMotion {
            layer.removeAnimation(forKey: "fade")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = value
            CATransaction.commit()
            return
        }
        let initial = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = value
        CATransaction.commit()
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = initial
        animation.toValue = value
        animation.duration = duration
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        animation.fillMode = .backwards
        layer.add(animation, forKey: "fade")
    }

    func dismiss() {
        guard !dismissing else { return }
        dismissing = true
        stopScanning()
        fade(content, to: 0, duration: reduceMotion ? 0.12 : 0.16)
        moveContent(to: CGPoint(x: root.bounds.midX, y: root.bounds.maxY - geometry.attachmentHeight + 20 * notchScale))
        let duration: CFTimeInterval = reduceMotion ? 0.12 : 0.36
        morph(width: geometry.closedWidth, bodyHeight: geometry.closedBodyHeight, duration: duration)
        if geometry.notch == nil { fade(pill, to: 0, duration: duration) }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.03) { [weak self] in self?.quit() }
    }

    func quit() {
        FileHandle.standardInput.readabilityHandler = nil
        NSApp.terminate(nil)
    }

    func cancel() {
        guard !done else { return }
        done = true
        FileHandle.standardOutput.write(Data("CANCEL\n".utf8))
        stopScanning()
        dismiss()
    }

    private var lifetimeEnd: DispatchWorkItem?
    private func quit(after lifetime: TimeInterval) {
        lifetimeEnd?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.quit() }
        lifetimeEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime, execute: work)
    }

    // ---------- protocole du daemon (inchangé) ----------
    private var lastHint: String?
    func command(_ line: String) {
        if standbyMode {
            if line == "QUIT" { quit() }
            return
        }
        let event = line.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !done {
            if ["LIGHT", "TURN", "LOOK", "BLINK", "SCAN"].contains(event), lastHint == event { return }
            lastHint = event
            if ["LIGHT", "TURN", "LOOK", "BLINK"].contains(event) { eventAppearance("warning", color: AMBER) }
            if ["SCAN", "PEER"].contains(event) { restoreScanAppearance() }
        }
        switch event {
        case "SUCCESS", "OK": succeed()
        case "LIGHT" where !done:
            setStateText("light", title: requestContext, detail: T("Use even lighting", "Éclairage uniforme"), color: AMBER)
        case "SCAN" where !done:   // back to the plain scan after a hint
            setStateText("scan", title: requestContext, detail: "", color: .white)
        case "TURN" where !done:
            setStateText("turn", title: requestContext, detail: T("Turn your head slightly", "Tournez un peu la tête"), color: .white)
        case "BLINK" where !done:
            setStateText("blink", title: requestContext, detail: T("Blink once", "Clignez des yeux"), color: .systemCyan)
        case "LOOK" where !done:
            setStateText("look", title: requestContext, detail: T("Look at camera", "Regardez la caméra"), color: .systemCyan)
        case "PEER" where !done:
            quit(after: 45)   // a person decides on the other Mac: longer than the scan
            setStateText("peer", title: requestContext, detail: T("Approve on your other Mac", "Approuvez sur votre autre Mac"), color: .systemCyan)
        case "MISMATCH": failed(T("No match", "Visage inconnu"), color: .systemRed)
        case "ATTENTION": failed(T("Check gaze", "Vérifiez le regard"), color: .systemCyan)
        case "DARK": failed(T("Check lighting", "Vérifiez la lumière"), color: AMBER)
        case "FAIL": failed()
        case "QUIT": quit()
        default: break
        }
    }

    func listenStdin() {
        let input = FileHandle.standardInput
        input.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.commandBuffer.append(data)
                while let newline = self.commandBuffer.firstIndex(of: 0x0a) {
                    let line = String(decoding: self.commandBuffer[..<newline], as: UTF8.self)
                    self.commandBuffer.removeSubrange(...newline)
                    self.command(line)
                }
                if data.isEmpty {
                    if !self.commandBuffer.isEmpty {
                        self.command(String(decoding: self.commandBuffer, as: UTF8.self))
                        self.commandBuffer.removeAll()
                    }
                    // Le daemon ferme stdin après SUCCESS/FAIL. L'animation finale
                    // doit se terminer avant la fermeture, même si EOF suit aussitôt.
                    if !self.done { self.quit() }
                }
            }
        }
    }
}

@main
struct FusionApplication {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // The capsule is always a black pill: resolve system colours for a dark surface
        // even when the Mac runs in Light Mode.
        app.appearance = NSAppearance(named: .darkAqua)
        let hud = HUD()
        app.delegate = hud
        withExtendedLifetime(hud) { app.run() }
    }
}
