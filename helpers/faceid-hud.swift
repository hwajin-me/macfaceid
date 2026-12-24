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
private let hoverHaptics = preferences?.object(forKey: "faceid.notchHaptics") as? Bool ?? true
// What asked for authentication ("System Settings: unlock", "sudo"), shown as the HUD title so a
// scan is never approved without saying what for. Printable, single line, bounded.
private let requestContext: String = {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--context"), i + 1 < args.count else { return "Mugshot" }
    let text = HUDText.bounded(args[i + 1])
    return text.trimmingCharacters(in: .whitespaces).isEmpty ? "Mugshot" : text
}()
private func screenIsLocked() -> Bool {
    guard let values = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return values["CGSSessionScreenIsLocked"] as? Bool ?? false
}
private let sessionIsLocked = screenIsLocked()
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
private let hudCopy = HUDText.read(preferences)
private func copyFor(_ state: String) -> HUDText.Lines {
    HUDText.resolve(state, request: requestContext, values: hudCopy)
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
    private var hapticArea: NSTrackingArea?
    private var hapticHover = FusionHoverState()
    private var lastHaptic: TimeInterval = 0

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

    private var pointerInside: Bool { pointer(in: target) }

    private func pointer(in rect: CGRect) -> Bool {
        guard let window else { return false }
        return rect.contains(convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Keep a hover only while the pointer is really there: its exit event may have been lost.
        let moved = hover.needsRebuild(at: window.map { $0.convertToScreen(convert(bounds, to: nil)) })
        guard moved || !pointerInside else { return }
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        if let hapticArea { removeTrackingArea(hapticArea) }
        hapticArea = nil
        resetHover()
        if hoverHaptics {
            // The camera housing and the control below it count as one area.
            let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hapticArea = area
        }
        guard hoverMode else { return }
        let area = NSTrackingArea(rect: target, options: [.activeAlways, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    func resetHover() {
        dwell?.cancel()
        hover.reset(pointerInside: pointerInside)
        hapticHover.reset(pointerInside: pointer(in: bounds))
    }

    override func mouseEntered(with event: NSEvent) {
        if let hapticArea, event.trackingArea === hapticArea {
            // Once unlocked, the app gives the feedback.
            let now = ProcessInfo.processInfo.systemUptime
            if hapticHover.enter(), now - lastHaptic >= 0.25, screenIsLocked() {
                lastHaptic = now
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            return
        }
        // An event left over from a replaced area must never start a scan.
        guard let tracking, event.trackingArea === tracking else { return }
        guard hover.enter() else { return }
        let entered = ContinuousClock.now
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.pointerInside else { self.hover.exit(); return }
            // This clock keeps counting during sleep: a dwell that ends late was interrupted.
            guard ContinuousClock.now - entered < .seconds(2) else { return }
            guard self.window?.isVisible == true, FusionDisplay.hasAwakeScreen else { return }
            self.onScan?()
        }
        dwell = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    override func mouseExited(with event: NSEvent) {
        if let hapticArea, event.trackingArea === hapticArea { hapticHover.exit(); return }
        guard let tracking, event.trackingArea === tracking else { return }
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
    var sourceLabel: CATextLayer?
    var label: CATextLayer!
    var subtitle: CATextLayer!
    var statusDot: CALayer!
    var done = false {
        didSet {
            guard done else { return }
            hideFill()
            // After a right pattern its own animation ends it.
            if !patternMatched { patterns?.close() }
        }
    }
    private var patterns: PatternOverlay?
    private var patternMatched = false
    private var toneRevision = 0
    private var fill: NSWindow?
    private var fillScreens: [NSScreen] = []
    private let fillStyle = preferences?.string(forKey: "faceid.fillStyle") ?? "notch"
    private let fillSpeed = effectValue("fillSpeed", range: 0.75...1.5, fallback: 1)
    private var fillGeometry: IslandGeometry?

    private var reducedFill: Bool {
        reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    private func reveal(_ panel: NSWindow, opening: Bool) {
        guard let layer = panel.contentView?.layer, !reducedFill, fillStyle != "fade",
              let geometry = fillGeometry else { return }
        let bounds = layer.bounds
        let x = geometry.windowFrame.midX - panel.frame.minX
        let top = geometry.windowFrame.maxY - panel.frame.minY
        let width = geometry.closedWidth
        let seed = fillStyle == "curtain"
            ? CGRect(x: -48, y: top - 2, width: bounds.width + 96, height: 4)
            : CGRect(x: x - width / 2, y: top - 34, width: width, height: 34)
        let radius = min(16, seed.height / 2, seed.width / 2)
        let small = CGPath(roundedRect: seed, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let full = CGPath(roundedRect: bounds.insetBy(dx: -48, dy: -48),
                          cornerWidth: 46, cornerHeight: 46, transform: nil)
        let mask = CAShapeLayer()
        mask.frame = bounds
        let path = CABasicAnimation(keyPath: "path")
        path.fromValue = opening ? small : (layer.mask?.presentation() as? CAShapeLayer)?.path ?? full
        path.toValue = opening ? full : small
        path.duration = (opening ? 0.34 : 0.24) / fillSpeed
        path.timingFunction = opening ? CAMediaTimingFunction(controlPoints: 0.2, 0.78, 0.22, 1)
                                    : CAMediaTimingFunction(controlPoints: 0.55, 0, 0.85, 0.42)
        mask.path = opening ? full : small
        layer.mask = mask
        mask.add(path, forKey: "notchReveal")
    }

    private func hideFill() {
        guard let panel = fill else { return }
        fill = nil
        reveal(panel, opening: false)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reducedFill ? 0.14 : 0.24 / fillSpeed
            panel.animator().alphaValue = 0
        } completionHandler: { panel.orderOut(nil) }
    }

    private func setTone(_ name: String) {
        guard let gradient = fill?.contentView?.layer as? CAGradientLayer, !done else { return }
        let color: NSColor
        switch name {
        case "AMBER": color = NSColor(srgbRed: 1, green: 0.86, blue: 0.62, alpha: 1)
        case "MINT": color = NSColor(srgbRed: 0.76, green: 0.94, blue: 0.76, alpha: 1)
        case "SKY": color = NSColor(srgbRed: 0.63, green: 0.92, blue: 1, alpha: 1)
        default: color = NSColor(white: 0.92, alpha: 1)
        }
        let stops = [color, color.blended(withFraction: 0.18, of: .white) ?? color, color]
            .map { ($0.usingColorSpace(.sRGB) ?? $0).cgColor }
        let transition = CABasicAnimation(keyPath: "colors")
        transition.fromValue = gradient.presentation()?.colors ?? gradient.colors
        transition.toValue = stops
        transition.duration = 0.13
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        toneRevision += 1
        let revision = toneRevision
        if name != "NEUTRAL" {
            CATransaction.setCompletionBlock { [weak self, weak gradient] in
                guard let self, let gradient, self.toneRevision == revision, !self.done,
                      let panel = self.fill, panel.isVisible, panel.contentView?.layer === gradient,
                      panel.screen != nil, panel.alphaValue >= 0.5,
                      panel.occlusionState.contains(.visible) else { return }
                FileHandle.standardOutput.write(Data((name + "\n").utf8))
            }
        }
        gradient.colors = stops
        gradient.add(transition, forKey: "tone")
        CATransaction.commit()
    }

    private func showFill(index: Int) {
        guard !done, !previewMode, preferences?.bool(forKey: "faceid.darkScreenFill") == true else { return }
        if fillScreens.isEmpty {
            fillScreens = FusionDisplay.illuminationScreens
            FileHandle.standardOutput.write(Data("SCREENS \(fillScreens.count)\n".utf8))
        }
        guard fillScreens.indices.contains(index),
              FusionDisplay.illuminationScreens.contains(fillScreens[index]) else { hideFill(); return }
        hideFill()
        let screen = fillScreens[index]
        fillGeometry = IslandGeometry(screen: screen)
        let panel = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.sharingType = .none
        panel.collectionBehavior = [.stationary, .fullScreenAuxiliary]
        // Keep system prompts and the cancel control above this translucent light.
        panel.level = .floating
        let gradient = CAGradientLayer()
        gradient.colors = [NSColor(srgbRed: 1, green: 0.86, blue: 0.74, alpha: 1).cgColor,
                           NSColor.white.cgColor,
                           NSColor(srgbRed: 0.75, green: 0.91, blue: 1, alpha: 1).cgColor]
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        panel.contentView?.layer = gradient
        panel.contentView?.wantsLayer = true
        gradient.frame = CGRect(origin: .zero, size: screen.frame.size)
        panel.alphaValue = 0
        fill = panel
        panel.orderFrontRegardless()
        lockScreenSpace?.attach(panel)
        reveal(panel, opening: true)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reducedFill ? 0.14 : 0.34 / fillSpeed
            panel.animator().alphaValue = 0.55
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak panel] in
            if self?.fill === panel { self?.hideFill() }
        }
    }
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
                self, selector: #selector(displaysWoke),
                name: NSWorkspace.screensDidWakeNotification, object: nil)
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(displaysSlept),
                name: NSWorkspace.screensDidSleepNotification, object: nil)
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

    // A hover from before sleep must not start a scan, during sleep or after waking.
    @objc private func displaysSlept() { standbyView?.resetHover() }

    @objc private func displaysWoke() {
        standbyView?.resetHover()
        displayChanged()
    }

    @objc private func displayChanged() {
        if fill != nil { hideFill() }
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
                // The contents start over as a plain scan: say again what was being asked.
                if let hint = lastHint, Self.hints.contains(hint) {
                    lastHint = nil
                    replaying = true
                    command(hint)
                    replaying = false
                }
            }
            lockScreenSpace?.attach(window)
            patterns?.reposition()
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
        clickView.setAccessibilityLabel(requestContext == "Mugshot" ? "Face ID" : requestContext)
        clickView.setAccessibilityValue(copyFor("scan").announcement)
        clickView.setAccessibilityHelp(copyFor("unlock").message)
        clickView.wantsLayer = true
        window.contentView = clickView
        buildLayers(in: clickView.layer!, scale: screenScale)
        appear()
        startScanning()
    }

    private func configureStandby() {
        let width = standbyWidth(geometry)
        let height = standbyBodyHeight + geometry.attachmentHeight
        let title = copyFor("unlock").title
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
        text.truncationMode = .end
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
        // Always keep the original requester visible above editable copy.
        if requestContext != "Mugshot" {
            sourceLabel = textLayer(requestContext, size: 10, weight: .medium,
                          frame: CGRect(x: textX, y: top - 35, width: textWidth, height: 14),
                          color: .lightGray, scale: scale)
        }
        sourceLabel?.isHidden = copyFor("scan").title == requestContext
        label = textLayer(copyFor("scan").title, size: 18, weight: .semibold,
                          frame: CGRect(x: textX, y: top - 36 - 24, width: textWidth, height: 24),
                          color: .white, scale: scale)
        subtitle = textLayer(copyFor("scan").message,
                             size: 11, weight: .regular,
                             frame: CGRect(x: textX + 9, y: top - 64 - 17,
                                           width: textWidth - 9, height: 17),
                             color: NSColor(white: 0.72, alpha: 1), scale: scale)
        fitText()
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

    /// Longer languages and custom texts get smaller before they are cut off.
    func fitText() {
        for (layer, size, smallest, weight) in [(label!, 18.0, 14.0, NSFont.Weight.semibold), (subtitle!, 11.0, 9.0, .regular)] {
            let width = ((layer.string as? String ?? "") as NSString)
                .size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width
            layer.fontSize = max(smallest, size * min(1, layer.bounds.width / max(1, width)))
        }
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

    func succeed(shape: Bool = false) {
        guard !done else { return }
        done = true
        stopScanning()
        let waiting = !lockScreenMode && ProcessInfo.processInfo.environment["FACEID_PEER_REQUIRED"] == "1"
        setStateText(shape ? "shapeSuccess" : waiting ? "waiting" : "success", color: GREEN)
        fade(faceLayer, to: 0, duration: 0.18)
        fade(circle, to: 1, duration: 0.12)
        fade(mark, to: 1, duration: 0.12)
        eventAppearance("success", color: GREEN)
        stroke(circle, duration: 0.26)
        stroke(mark, duration: 0.20, delay: 0.10)
        compact()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in self?.dismiss() }
    }

    func showPassword(_ state: String, color: NSColor = AMBER) {
        stopScanning()
        setStateText(state, color: color)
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

    func failed(_ state: String = "failure", color: NSColor = .systemOrange) {
        guard !done else { return }
        done = true
        showPassword(state, color: color)
        eventAppearance("error", color: color)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.dismiss() }
    }

    func setStateText(_ state: String, color: NSColor) {
        let lines = copyFor(state)
        setText(lines.title, detail: lines.message, color: color)
    }

    func setText(_ title: String, detail: String, color: NSColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sourceLabel?.isHidden = title == requestContext
        label.string = title
        subtitle.string = detail
        fitText()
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
        guard !replaying else { return }
        lifetimeEnd?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.quit() }
        lifetimeEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime, execute: work)
    }

    // ---------- protocole du daemon (inchangé) ----------
    /// A prompt shown again after a display change does not get more time.
    private var replaying = false
    private var lastHint: String?
    private static let hints: Set = ["LIGHT", "TURN", "LOOK", "BLINK", "BLINK_SLOW", "PEER", "SHAPE", "SHAPE_WRONG"]
    func command(_ line: String) {
        if standbyMode {
            if line == "QUIT" { quit() }
            return
        }
        let event = line.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if event == "FILL" { showFill(index: 0); return }
        if event.hasPrefix("DISPLAY "), let index = Int(event.dropFirst(8)) { showFill(index: index); return }
        if ["AMBER", "MINT", "SKY", "NEUTRAL"].contains(event) { setTone(event); return }
        if event.hasPrefix("PATTERNS ") { return watchPatterns(event.dropFirst(9)) }
        if event == "PEER" || event == "QUIT" { hideFill(); patterns?.close() }
        if !done {
            if ["LIGHT", "TURN", "LOOK", "BLINK", "BLINK_SLOW", "SCAN"].contains(event), lastHint == event { return }
            lastHint = event
            if ["LIGHT", "TURN", "LOOK", "BLINK", "BLINK_SLOW"].contains(event) { eventAppearance("warning", color: AMBER) }
            if ["SCAN", "PEER", "SHAPE"].contains(event) { restoreScanAppearance() }
        }
        switch event {
        case "SUCCESS", "OK": succeed()
        case "SHAPE_OK":
            patternMatched = true
            patterns?.result(true)
            succeed(shape: true)
        case "SHAPE" where !done:
            patterns?.invite()
            setStateText("shape", color: .white)
        case "SHAPE_WRONG" where !done:
            if !replaying { patterns?.result(false) }
            setStateText("shapeWrong", color: AMBER)
        case "LIGHT" where !done:
            setStateText("light", color: AMBER)
        case "SCAN" where !done:   // back to the plain scan after a hint
            setStateText("scan", color: .white)
        case "TURN" where !done:
            setStateText("turn", color: .white)
        case "BLINK_SLOW" where !done:
            setStateText("blinkSlow", color: .systemCyan)
        case "BLINK" where !done:
            setStateText("blink", color: .systemCyan)
        case "LOOK" where !done:
            setStateText("look", color: .systemCyan)
        case "PEER" where !done:
            quit(after: 45)   // a person decides on the other Mac: longer than the scan
            setStateText("peer", color: .systemCyan)
        case "MISMATCH": failed("mismatch", color: .systemRed)
        case "ATTENTION": failed("attention", color: .systemCyan)
        case "DARK": failed("dark", color: AMBER)
        case "FAIL": failed()
        case "QUIT": quit()
        default: break
        }
    }

    private func watchPatterns(_ kinds: Substring) {
        guard patterns == nil, !done, !previewMode, !kinds.isEmpty else { return }
        patterns = PatternOverlay(
            shapes: kinds.contains("S"), paths: kinds.contains("P"),
            visible: preferences?.object(forKey: "faceid.patternVisible") as? Bool ?? true,
            accent: .systemCyan, scale: notchScale, reduceMotion: reduceMotion,
            origin: { [weak self] in
                guard let frame = self?.geometry.windowFrame else { return .zero }
                return CGPoint(x: frame.midX, y: frame.minY - 6)
            },
            attach: { [weak self] in self?.lockScreenSpace?.attach($0) })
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
