import AppKit
import CoreGraphics

struct FusionHoverState {
    private var canEnter = true
    private var placement: CGRect?

    // AppKit also asks for new tracking areas when nothing moved. Only a new place on screen (or
    // no window yet) invalidates the current hover; otherwise a pending dwell must continue.
    mutating func needsRebuild(at next: CGRect?) -> Bool {
        defer { placement = next }
        return next == nil || next != placement
    }

    mutating func reset(pointerInside: Bool) { canEnter = !pointerInside }
    mutating func exit() { canEnter = true }

    mutating func enter() -> Bool {
        guard canEnter else { return false }
        canEnter = false
        return true
    }
}

struct FusionDisplay: Equatable, Identifiable {
    static let automatic = "auto"
    static let primary = "primary"
    static let preferenceKey = "FACEID_LOCK_HUD_DISPLAY"

    let id: String
    let isBuiltIn: Bool
    let position: CGPoint

    static func selected(in displays: [Self], preference: String) -> Self? {
        if preference == primary { return displays.first }
        if preference != automatic, !preference.isEmpty,
           let specific = displays.first(where: { $0.id == preference }) { return specific }
        return displays.first(where: \.isBuiltIn) ?? displays.first
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private static func describe(_ screen: NSScreen) -> Self {
        let display = displayID(for: screen)
        let uuid = display.flatMap { CGDisplayCreateUUIDFromDisplayID($0)?.takeRetainedValue() }
        let id = uuid.map { CFUUIDCreateString(nil, $0) as String } ?? ""
        return Self(id: id, isBuiltIn: display.map { CGDisplayIsBuiltin($0) != 0 } ?? false,
                    position: screen.frame.origin)
    }

    static func available() -> [Self] { NSScreen.screens.map(describe) }

    static func choices(in displays: [Self]) -> [Self] {
        var seen = Set<String>()
        return displays.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }.sorted { first, second in
            if first.position.x != second.position.x { return first.position.x < second.position.x }
            return first.position.y > second.position.y
        }
    }

    static func screen(preference: String) -> NSScreen? {
        let screens = NSScreen.screens.filter(isAwake)
        let displays = screens.map(describe)
        guard let selected = selected(in: displays, preference: preference),
              let index = displays.firstIndex(of: selected) else { return nil }
        return screens[index]
    }

    // AppKit orders the primary menu-bar screen first, regardless of keyboard focus.
    static var illuminationScreens: [NSScreen] { NSScreen.screens.filter(isAwake) }

    static var hasAwakeScreen: Bool {
        NSScreen.screens.contains(where: isAwake)
    }

    private static func isAwake(_ screen: NSScreen) -> Bool {
        displayID(for: screen).map { CGDisplayIsAsleep($0) == 0 } ?? true
    }
}
