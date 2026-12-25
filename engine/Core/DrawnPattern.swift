import Foundation

// Beta: a path drawn with one finger over nine points, as on a phone. The points
// are a phone-sized square in the middle of the trackpad, the same in millimetres on every one. Like the finger shape it can be
// watched and copied. The sealed value is in SealLimits.swift.

extension DrawnPattern {
    /// Millimetres between neighbouring points; less only on a trackpad too small for it.
    static let pitch = 20.0
    static func pitch(on size: FingerPoint) -> Double { min(pitch, size.x / 3, size.y / 3) }
    /// Centre of a point, 0...1 from the bottom left. Points count from the top left, row by row.
    /// `size`: the trackpad in millimetres.
    static func centre(_ node: Int, on size: FingerPoint) -> FingerPoint {
        let step = pitch(on: size)
        return FingerPoint(x: 0.5 + Double(node % 3 - 1) * step / size.x, y: 0.5 + Double(1 - node / 3) * step / size.y)
    }
    /// The point under a finger, if it is close to one.
    static func node(at p: FingerPoint, on size: FingerPoint, within reach: Double = 0.38) -> Int? {
        guard (0...1).contains(p.x), (0...1).contains(p.y), size.x > 0, size.y > 0 else { return nil }
        let step = pitch(on: size)
        // In steps from the middle point.
        let x = (p.x - 0.5) * size.x / step, y = (0.5 - p.y) * size.y / step
        let column = x.rounded(), row = y.rounded()
        guard abs(column) <= 1, abs(row) <= 1, hypot(x - column, y - row) <= reach else { return nil }
        return Int(column) + 1 + 3 * (Int(row) + 1)
    }
}

/// One finger rests on a point, then draws, then lifts. The rest at the start tells a pattern from
/// moving the pointer; a second finger ends it.
struct PatternStroke {
    static let rest: TimeInterval = 0.3, drift = 3.0
    /// A landing finger rolls: moving this long after it touches only moves where the rest starts.
    static let settle: TimeInterval = 0.08
    /// A palm or thumb brushing the trackpad this briefly does not end the stroke.
    static let graze: TimeInterval = 0.06
    /// The first point is found blind, so it takes a finger from further off (in steps, under half).
    static let startReach = 0.48
    private enum Phase { case idle, resting, drawing, blocked }
    private var phase = Phase.idle
    private let began: TimeInterval
    private var last: TimeInterval?
    private var id = 0
    private var since: TimeInterval = 0
    private var touched: TimeInterval = 0
    private var crowded: TimeInterval?
    private var landed = FingerPoint(x: 0, y: 0)
    private var previous = FingerPoint(x: 0, y: 0)
    private(set) var nodes: [Int] = []
    /// Where the finger is now, 0...1, while drawing.
    private(set) var tip: FingerPoint?

    init(now: TimeInterval) { began = now }

    var drawing: Bool { phase == .drawing }
    /// How much of the rest at the start is done.
    func progress(_ now: TimeInterval) -> Double {
        phase == .resting ? min(1, (now - since) / Self.rest) : phase == .drawing ? 1 : 0
    }

    /// Contacts in millimetres. Returns the points once the finger lifts, however few.
    mutating func update(_ contacts: [Int: FingerPoint], size: FingerPoint, now: TimeInterval) -> [Int]? {
        // No frames arrive while nothing touches: after a lift, any pause is fine.
        if let last { if phase != .idle, now - last > FingerHold.gap, !contacts.isEmpty { end(.blocked) } }
        else if now - began < 0.15, !contacts.isEmpty { phase = .blocked }
        last = now
        guard !contacts.isEmpty else {
            let drawn = phase == .drawing && nodes.count > 1 ? nodes : nil
            end(.idle)
            return drawn
        }
        guard phase != .blocked else { return nil }
        var contacts = contacts
        if phase != .idle, contacts.count > 1, let own = contacts[self.id] {
            if crowded == nil { crowded = now }
            guard now - (crowded ?? now) < Self.graze else { end(.blocked); return nil }
            contacts = [self.id: own]   // the drawing finger goes on meanwhile
        } else { crowded = nil }
        guard contacts.count == 1, let (id, mm) = contacts.first, phase == .idle || id == self.id,
              size.x > 0, size.y > 0 else { end(.blocked); return nil }
        let p = FingerPoint(x: mm.x / size.x, y: mm.y / size.y)
        switch phase {
        case .idle:
            (phase, self.id, since, touched, landed) = (.resting, id, now, now, mm)
        case .resting:
            // Moving before the rest is over is only the pointer.
            if hypot(mm.x - landed.x, mm.y - landed.y) > Self.drift {
                if now - touched <= Self.settle { (since, landed) = (now, mm) } else { end(.blocked) }
                break
            }
            guard now - since >= Self.rest else { break }
            guard let start = DrawnPattern.node(at: p, on: size, within: Self.startReach) else { end(.blocked); break }
            (phase, nodes, previous, tip) = (.drawing, [start], p, p)
        case .drawing:
            // A fast finger skips frames: look along the way too.
            let steps = max(1, Int((hypot(p.x - previous.x, p.y - previous.y) / 0.02).rounded(.up)))
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                let q = FingerPoint(x: previous.x + (p.x - previous.x) * t, y: previous.y + (p.y - previous.y) * t)
                if let node = DrawnPattern.node(at: q, on: size) { nodes = DrawnPattern.adding(node, to: nodes) }
            }
            (previous, tip) = (p, p)
        case .blocked: break
        }
        return nil
    }
    private mutating func end(_ phase: Phase) { (self.phase, nodes, tip) = (phase, [], nil) }
}

/// What the trackpad was used for: a held shape or a drawn path.
enum PatternEntry: Equatable {
    case shape([FingerPoint]), path([Int])
}

/// The sealed patterns one request accepts.
struct PatternSet: Equatable {
    var shape: FingerShape?
    var path: DrawnPattern?
    var isEmpty: Bool { shape == nil && path == nil }
    /// Nil for something that was no attempt: a kind that is not set, or a path too short to be one.
    func judge(_ entry: PatternEntry) -> Bool? {
        switch entry {
        case .shape(let placed): return shape.map { $0.matches(placed) }
        case .path(let nodes): return nodes.count < DrawnPattern.minimum ? nil : path.map { $0.nodes == nodes }
        }
    }
}
