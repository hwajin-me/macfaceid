import AppKit

/// The trackpad as a picture: nine points, the fingers on it and the path being drawn.
/// Used by the settings sheets and, while a request waits, below the notch.
final class PatternPadView: NSView {
    struct Frame: Equatable {
        /// Fingers and the end of the path, 0...1 from the bottom left of the trackpad.
        var touches: [Int: FingerPoint] = [:]
        var nodes: [Int] = []
        var tip: FingerPoint?
        /// How much of the hold is done.
        var progress = 0.0
    }

    var accent = NSColor.controlAccentColor { didSet { paint() } }
    /// The trackpad in millimetres: the points keep their real place and size on it.
    var surface = FingerPoint(x: 157.8, y: 97.8) { didSet { if surface != oldValue { needsLayout = true } } }
    var showsPoints = true { didSet { dots.forEach { $0.isHidden = !showsPoints } } }
    /// Hides fingers and path from anyone looking on; only the hold is shown.
    var concealed = false { didSet { paint() } }
    var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    var onDark = false { didSet { paint() } }

    private let content = CALayer(), plate = CAShapeLayer(), ring = CAShapeLayer(), trail = CAShapeLayer()
    private let dots = (0..<9).map { _ in CALayer() }
    private var fingers: [Int: CALayer] = [:]
    private(set) var frameShown = Frame()
    private var tone: NSColor?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(content)
        for line in [plate, ring, trail] {
            line.fillColor = nil
            content.addSublayer(line)
        }
        (ring.lineWidth, ring.strokeEnd, ring.lineCap) = (3, 0, .round)
        (trail.lineCap, trail.lineJoin) = (.round, .round)
        dots.forEach(content.addSublayer)
        setAccessibilityElement(false)
        paint()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private var unit: CGFloat { min(bounds.width / 3, bounds.height / 3) }
    /// Between two points.
    private var step: CGFloat { bounds.width * DrawnPattern.pitch(on: surface) / surface.x }
    private var dotSize: CGFloat { max(5, step * 0.18) }
    private func centre(_ node: Int) -> CGPoint { place(DrawnPattern.centre(node, on: surface)) }
    private func place(_ p: FingerPoint) -> CGPoint { CGPoint(x: p.x * bounds.width, y: p.y * bounds.height) }

    override func layout() {
        super.layout()
        still {
            content.frame = bounds
            for line in [plate, ring, trail] { line.frame = bounds }
            let edge = bounds.insetBy(dx: 2, dy: 2), radius = min(16, max(1, min(edge.width, edge.height) / 2))
            if edge.width > 0, edge.height > 0 {
                plate.path = CGPath(roundedRect: edge, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ring.path = plate.path
            }
            trail.lineWidth = max(3, step * 0.12)
            for (node, dot) in dots.enumerated() {
                dot.bounds = CGRect(x: 0, y: 0, width: dotSize, height: dotSize)
                dot.cornerRadius = dotSize / 2
                dot.position = centre(node)
            }
        }
        draw(frameShown)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); paint() }

    func show(_ next: Frame) {
        guard next != frameShown else { return }
        let before = frameShown
        frameShown = next
        // A new hand clears the last result.
        if tone != nil, !next.touches.isEmpty, before.touches.isEmpty { tone = nil; paint() }
        draw(next)
        guard !concealed else { return }
        for node in next.nodes where !before.nodes.contains(node) { pop(dots[node]) }
    }

    /// Right: a green wave. Wrong: red and a shake.
    func result(_ ok: Bool) {
        tone = ok ? .systemGreen : .systemRed
        paint()
        draw(frameShown)
        still { ring.strokeEnd = 1 }
        guard !reduceMotion else { return }
        if ok {
            let wave = concealed || frameShown.nodes.isEmpty ? Array(0..<9) : frameShown.nodes
            if showsPoints { for (i, node) in wave.enumerated() { pop(dots[node], after: Double(i) * 0.035) } }
        } else {
            let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
            shake.values = [0, -9, 8, -6, 4, 0]
            shake.duration = 0.38
            content.add(shake, forKey: "shake")
        }
    }
    func clear() {
        tone = nil
        frameShown = Frame()
        paint()
        draw(frameShown)
    }

    private func draw(_ f: Frame) {
        guard bounds.width > 0 else { return }
        still {
            ring.strokeEnd = tone != nil ? 1 : min(1, max(0, f.progress))
            let path = CGMutablePath()
            if !concealed, let first = f.nodes.first {
                path.move(to: centre(first))
                f.nodes.dropFirst().forEach { path.addLine(to: centre($0)) }
                if let tip = f.tip { path.addLine(to: place(tip)) }
            }
            trail.path = path
            for (node, dot) in dots.enumerated() {
                let lit = !concealed && f.nodes.contains(node)
                dot.backgroundColor = colour(lit ? strong : quiet)
                dot.shadowOpacity = lit ? 0.8 : 0
            }
        }
        let shown = concealed ? [:] : f.touches
        for (id, finger) in fingers where shown[id] == nil {
            fingers[id] = nil
            leave(finger)
        }
        for (id, point) in shown {
            let finger = fingers[id] ?? arrive(id)
            still { finger.position = place(point) }
        }
    }

    private func arrive(_ id: Int) -> CALayer {
        let finger = CALayer(), size = max(20, unit * (showsPoints ? 0.34 : 0.52))
        still {
            finger.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            finger.cornerRadius = size / 2
            finger.borderWidth = 2
            tint(finger)
            content.addSublayer(finger)
        }
        fingers[id] = finger
        guard !reduceMotion else { return finger }
        let spring = CASpringAnimation(keyPath: "transform.scale")
        (spring.fromValue, spring.toValue, spring.damping, spring.stiffness) = (0.2, 1, 13, 260)
        spring.duration = min(0.6, spring.settlingDuration)
        finger.add(spring, forKey: "arrive")
        return finger
    }
    private func leave(_ finger: CALayer) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(reduceMotion ? 0.05 : 0.2)
        CATransaction.setCompletionBlock { finger.removeFromSuperlayer() }
        finger.opacity = 0
        if !reduceMotion { finger.transform = CATransform3DMakeScale(1.5, 1.5, 1) }
        CATransaction.commit()
    }
    private func pop(_ dot: CALayer, after delay: Double = 0) {
        guard !reduceMotion else { return }
        let bounce = CAKeyframeAnimation(keyPath: "transform.scale")
        (bounce.values, bounce.keyTimes, bounce.duration) = ([1, 2.1, 1], [0, 0.35, 1], 0.3)
        bounce.beginTime = dot.convertTime(CACurrentMediaTime(), from: nil) + delay
        dot.add(bounce, forKey: "pop")
    }

    private var strong: NSColor { tone ?? accent }
    private var quiet: NSColor {
        tone?.withAlphaComponent(0.55) ?? (onDark ? NSColor.white.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.75 : 0.4) : NSColor.secondaryLabelColor.withAlphaComponent(0.45))
    }
    private func tint(_ finger: CALayer) {
        finger.backgroundColor = colour(strong.withAlphaComponent(0.3))
        finger.borderColor = colour(strong)
        (finger.shadowColor, finger.shadowOffset, finger.shadowRadius, finger.shadowOpacity) = (colour(strong), .zero, 8, 0.7)
    }
    private func paint() {
        let workspace = NSWorkspace.shared
        still {
            plate.fillColor = colour(onDark ? NSColor.black.withAlphaComponent(workspace.accessibilityDisplayShouldReduceTransparency ? 1 : 0.82) : NSColor.secondaryLabelColor.withAlphaComponent(0.1))
            plate.strokeColor = colour(onDark ? NSColor.white.withAlphaComponent(workspace.accessibilityDisplayShouldIncreaseContrast ? 0.6 : 0.16) : NSColor.secondaryLabelColor.withAlphaComponent(0.3))
            ring.strokeColor = colour(strong)
            trail.strokeColor = colour(strong.withAlphaComponent(0.85))
            fingers.values.forEach(tint)
            for dot in dots { (dot.shadowColor, dot.shadowOffset, dot.shadowRadius) = (colour(strong), .zero, 6) }
        }
        draw(frameShown)
    }
    private func colour(_ c: NSColor) -> CGColor {
        var result = c.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { result = c.cgColor }
        return result
    }
    private func still(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}
