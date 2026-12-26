import Foundation

private final class Placements: FingerShapeSource {
    var rows: [PatternEntry]
    var touching = false, closed = false
    init(_ rows: [PatternEntry]) { self.rows = rows }
    convenience init(_ rows: [[FingerPoint]]) { self.init(rows.map { .shape($0) }) }
    func next() -> PatternEntry? { rows.isEmpty ? nil : rows.removeFirst() }
    func close() { closed = true }
}
private final class Nobody: DaemonCapture {
    func next() throws -> DaemonObservation? {
        Thread.sleep(forTimeInterval: 0.002)
        return DaemonObservation(score: 0.1, brightness: 100)
    }
    func close() {}
}

private final class Screen: DaemonHUDSession {
    var seen = [String](), last = "", cancelled = false
    func prompt(_ value: String) { if seen.last != value { seen.append(value) } }
    func finish(_ value: String) { last = value }
}

@main struct FingerShapeTests {
    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        if !value() { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
    static func points(_ p: [(Double, Double)]) -> [FingerPoint] { p.map { FingerPoint(x: $0.0, y: $0.1) } }
    static func moved(_ p: [FingerPoint], degrees: Double, x: Double = 0, y: Double = 0) -> [FingerPoint] {
        let a = degrees * .pi / 180
        return p.map { FingerPoint(x: $0.x * cos(a) - $0.y * sin(a) + x, y: $0.x * sin(a) + $0.y * cos(a) + y) }
    }
    static let spider = points([(10, 20), (35, 75), (70, 85), (105, 72), (125, 25)])
    static let relaxed = points([(30, 25), (45, 60), (62, 68), (80, 64), (97, 52)])

    static func main() throws {
        matching(); sealing(); holding(); paths(); strokes(); try sheet(); frames(); trackpads(); engine()
        print("OK: finger shape")
    }
    static func matching() {
        let shape = FingerShape(spider)!
        check(shape.matches(spider), "same placement")
        check(shape.matches(Array(spider.reversed())), "contact order is free")
        check(shape.matches(moved(spider, degrees: 12, x: 12, y: -8)), "moved and slightly turned")
        check(!shape.matches(moved(spider, degrees: 60)), "turned too far")
        check(!shape.matches(relaxed), "a resting hand is not the shape")
        check(!shape.matches(Array(spider.dropLast())), "a missing finger")
        check(!shape.matches(spider.map { FingerPoint(x: $0.x * 0.7, y: $0.y * 0.7) }), "a smaller hand")
        var off = spider; off[2].y -= 14
        check(!shape.matches(off), "one finger elsewhere")
        check(!shape.matches(spider.map { _ in FingerPoint(x: .nan, y: 0) }), "not a number")
        check(FingerShape(points([(0, 0), (20, 0), (40, 0)])) == nil, "three fingers are too few")
        check(FingerShape(points([(0, 0), (3, 0), (40, 0), (60, 9)])) == nil, "fingers on top of each other")
        check(FingerShape.enroll([spider, moved(spider, degrees: 5, x: 3), spider.reversed()])?.matches(spider) == true, "enrollment")
        check(FingerShape.enroll([spider, relaxed, spider]) == nil, "samples have to agree")
        let four = Array(spider.dropLast())
        check(FingerShape.enroll([four, four, four])?.matches(four) == true, "four fingers")
        check(FingerShape(points([(0, 0), (30, 0), (60, 0), (90, 0), (40, 40), (70, 40)])) == nil, "six fingers")
        let row = points([(20, 50), (42, 56), (64, 57), (86, 52)]), tight = points([(0, 0), (12, 0), (0, 12), (12, 12)])
        check(FingerShape(row) != nil && FingerShape.enroll([row, row, row]) == nil, "a resting row is refused")
        check(FingerShape.enroll([tight, tight, tight]) == nil, "a tight cluster is refused")
        for (n, hand) in [relaxed, relaxed.map { FingerPoint(x: -$0.x, y: $0.y) }].enumerated() {
            for size in [0.85, 1, 1.2] {
                let rest = moved(hand.map { FingerPoint(x: $0.x * size, y: $0.y * size) }, degrees: 10)
                check(FingerShape(rest)?.distinctive != true, "resting hand \(n) at \(size)")
                for skip in rest.indices {
                    var four = rest; four.remove(at: skip)
                    check(FingerShape(four)?.distinctive != true, "resting hand \(n) without finger \(skip)")
                }
            }
        }
        check(FingerShape(spider)!.distinctive && FingerShape(Array(spider.dropLast()))!.distinctive, "a spread hand is accepted")
        check(FingerShape(points([(0.1, 0), (8.1, 0), (40, 0), (60, 9)])) != nil, "exactly eight millimetres apart")
        func shifted(_ d: Double) -> [FingerPoint] { var p = spider; p[2].y += d; return p }
        check(shape.matches(shifted(9)) && !shape.matches(shifted(12)), "tolerance of one finger")
    }
    static func sealing() {
        var limits = SealLimits()
        check(limits.dictionary.keys.allSatisfy { !$0.hasPrefix("finger") }, "off leaves older seals unchanged")
        limits.shape = FingerShape(spider)
        check(SealLimits(limits.dictionary) == limits, "sealed and read back")
        var d = limits.dictionary; d["finger3"] = nil
        check(SealLimits(d) == nil, "a missing coordinate is refused")
        d = limits.dictionary; d["fingers"] = nil
        check(SealLimits(d) == nil, "coordinates without a count are refused")
        d = limits.dictionary; d["finger0"] = 99999
        check(SealLimits(d) == nil, "out of range is refused")
        d = limits.dictionary; d["finger99"] = 1
        check(SealLimits(d) == nil, "an extra coordinate is refused")
        check(limits.withoutShape == SealLimits(), "nothing of it in the preferences")
        d = limits.dictionary; d["fingers"] = 1 << 62
        check(SealLimits(d) == nil, "an absurd count is refused")
    }
    static func holding() {
        func contacts(_ p: [FingerPoint], _ dx: Double = 0) -> [Int: FingerPoint] {
            Dictionary(uniqueKeysWithValues: p.enumerated().map { ($0, FingerPoint(x: $1.x + dx, y: $1.y)) })
        }
        /// Feeds frames 10 ms apart and counts finished placements.
        func feed(_ hold: inout FingerHold, _ from: Double, _ to: Double, _ row: (Double) -> [Int: FingerPoint]) -> Int {
            stride(from: from, to: to, by: 0.01).reduce(0) { $0 + (hold.update(row($1), now: $1) == nil ? 0 : 1) }
        }
        var hold = FingerHold(now: 0)
        check(feed(&hold, 1, 1.5) { _ in contacts(spider) } == 0, "too short")
        check(feed(&hold, 1.5, 4) { _ in contacts(spider) } == 1, "counted once while held")
        _ = hold.update([:], now: 4)
        check(feed(&hold, 4.01, 5) { _ in contacts(spider) } == 1, "again after lifting")
        var sliding = FingerHold(now: 0)
        check(feed(&sliding, 1, 3) { contacts(spider, ($0 - 1) * 20) } == 0, "a swipe is not a shape")
        var resting = FingerHold(now: 0)
        check(feed(&resting, 0.01, 2) { _ in contacts(spider) } == 0, "fingers already there do not count")
        _ = resting.update([:], now: 2.5)
        check(feed(&resting, 3, 4) { _ in contacts(spider) } == 1, "until they lift")
        // A stall is not a lift.
        var stalled = FingerHold(now: 0)
        check(feed(&stalled, 1, 2) { _ in contacts(spider) } == 1, "held")
        check(feed(&stalled, 3, 5) { _ in contacts(spider) } == 0, "not again after a stall")
        var swiped = FingerHold(now: 0)
        check(feed(&swiped, 1, 3) { contacts(spider, min(20, ($0 - 1) * 60)) } == 0, "stopping after a swipe")
        var five = FingerHold(now: 0, count: 5)
        check(feed(&five, 1, 2) { _ in contacts(Array(spider.prefix(4))) } == 0, "a finger still missing is no miss")
        check(feed(&five, 2, 3) { _ in contacts(spider) } == 1, "and then it lands")
        // The fifth finger drops out of one frame in the middle of the hold.
        var flickering = FingerHold(now: 0, count: 5)
        check(feed(&flickering, 1, 1.66) { contacts($0 > 1.3 && $0 < 1.325 ? Array(spider.prefix(4)) : spider) } == 1,
              "a flicker does not restart the hold")
        var lifting = FingerHold(now: 0, count: 5)
        check(feed(&lifting, 1, 1.66) { contacts($0 > 1.3 && $0 < 1.45 ? Array(spider.prefix(4)) : spider) } == 0,
              "a real lift does")
        var three = FingerHold(now: 0)
        check(feed(&three, 1, 3) { _ in contacts(Array(spider.prefix(3))) } == 0, "three fingers")
    }
    static func sheet() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        check(!FingerShapeSheetLock.isHeld(in: directory), "no sheet yet")
        let first = FingerShapeSheetLock.take(in: directory), second = FingerShapeSheetLock.take(in: directory)
        check(first != nil && second != nil && FingerShapeSheetLock.isHeld(in: directory), "open sheet")
        close(first!)
        check(FingerShapeSheetLock.isHeld(in: directory), "the other sheet is still open")
        close(second!)
        check(!FingerShapeSheetLock.isHeld(in: directory), "closed")
        let later = directory + "/later"
        let made = FingerShapeSheetLock.take(in: later)
        check(made != nil && FingerShapeSheetLock.isHeld(in: later), "the folder is made when missing")
        if let made { close(made) }
        let file = later + "/" + FingerShapeSheetLock.name
        unlink(file)
        symlink("/dev/null", file)
        check(FingerShapeSheetLock.isHeld(in: later), "a lock that cannot be read counts as held")
    }
    static func frames() {
        let size = FingerPoint(x: 160, y: 100)
        var bytes = [UInt8](repeating: 0, count: Trackpad.stride * 2)
        func put<T>(_ value: T, _ at: Int) { bytes.withUnsafeMutableBytes { $0.storeBytes(of: value, toByteOffset: at, as: T.self) } }
        for i in 0..<2 {
            let o = i * Trackpad.stride
            put(7.5, o + 8); put(Int32(i + 1), o + 16); put(Int32(i == 0 ? 4 : 7), o + 20)
            put(Float(0.5), o + 32); put(Float(0.25), o + 36)
        }
        func read(_ timestamp: Double = 7.5) -> [Int: FingerPoint]? {
            bytes.withUnsafeBytes { Trackpad.contacts($0.baseAddress, count: 2, timestamp: timestamp, size: size) }
        }
        check(read() == [1: FingerPoint(x: 80, y: 25)], "touching contacts in millimetres")
        check(read(8) == nil, "an unexpected layout is dropped")
        put(Int32(3), 20)
        check(read()?.count == 1, "landing counts")
        put(Int32(9), 20)
        check(read() == nil, "an unknown state is dropped")
        put(Int32(4), 20); put(Int32(1), Trackpad.stride + 16); put(Int32(4), Trackpad.stride + 20)
        check(read() == nil, "the same path twice is dropped")
        put(Float.nan, 32)
        check(read() == nil, "not a number is dropped")
        check(Trackpad.contacts(nil, count: 1, timestamp: 0, size: size) == nil, "no data")
        check(Trackpad.contacts(nil, count: 0, timestamp: 0, size: size) == [:], "all lifted")
    }
    static func trackpads() {
        final class Device {}
        let builtIn = Device(), magic = Device(), mouse = Device()
        var connected: [(id: UInt64, device: AnyObject)] = [(1, builtIn), (3, mouse)], active = Set<UInt>()
        let pad = Trackpad(driver: .init(
            devices: { connected },
            size: { $0 === mouse ? nil : $0 === magic ? FingerPoint(x: 160, y: 115) : FingerPoint(x: 157.8, y: 97.8) },
            start: { active.insert(Trackpad.key($0)); return true }, stop: { active.remove(Trackpad.key($0)) }))
        var clock = 10.0, holds: [UInt: FingerHold] = [:], placed: [(UInt, [FingerPoint])] = [], lifted: [UInt] = []
        func handler(_ key: UInt, _ contacts: [Int: FingerPoint], _ size: FingerPoint) {
            if contacts.isEmpty { lifted.append(key) }
            var hold = holds[key] ?? FingerHold(now: 0, count: 5)
            if let p = hold.update(contacts, now: clock) { placed.append((key, p)) }
            holds[key] = hold
        }
        /// The same millimetres on a trackpad of any size.
        func touch(_ device: Device, _ points: [FingerPoint], _ size: FingerPoint) {
            var bytes = [UInt8](repeating: 0, count: Trackpad.stride * max(1, points.count))
            bytes.withUnsafeMutableBytes { b in
                for (i, p) in points.enumerated() {
                    let o = i * Trackpad.stride
                    b.storeBytes(of: clock, toByteOffset: o + 8, as: Double.self)
                    b.storeBytes(of: Int32(i), toByteOffset: o + 16, as: Int32.self)
                    b.storeBytes(of: Int32(4), toByteOffset: o + 20, as: Int32.self)
                    b.storeBytes(of: Float(p.x / size.x), toByteOffset: o + 32, as: Float.self)
                    b.storeBytes(of: Float(p.y / size.y), toByteOffset: o + 36, as: Float.self)
                }
            }
            bytes.withUnsafeBytes { pad.deliver(Trackpad.key(device), $0.baseAddress, count: points.count, timestamp: clock) }
        }
        let small = FingerPoint(x: 157.8, y: 97.8), large = FingerPoint(x: 160, y: 115), shape = FingerShape(spider)!
        let id = pad.listen(handler)
        check(id != nil && pad.count == 1 && active == [Trackpad.key(builtIn)], "a mouse is not read")
        connected.append((2, magic))
        pad.refresh()
        check(pad.count == 2, "a trackpad connected later is read")
        // A resting hand on one does not disturb the shape on the other.
        for _ in 0..<80 { clock += 0.01; touch(builtIn, Array(relaxed.prefix(2)), small); touch(magic, spider, large) }
        check(placed.count == 1 && placed[0].0 == Trackpad.key(magic) && shape.matches(placed[0].1), "the same shape on either")
        // Fingers split over two trackpads are no shape.
        placed = []; holds = [:]
        for _ in 0..<80 { clock += 0.01; touch(builtIn, Array(spider.prefix(3)), small); touch(magic, Array(spider.suffix(2)), large) }
        check(placed.isEmpty, "not split over two")
        lifted = []
        connected.removeAll { $0.id == 2 }
        pad.refresh()
        check(pad.count == 1 && lifted == [Trackpad.key(magic)] && !active.contains(Trackpad.key(magic)), "disconnecting lifts its fingers")
        touch(magic, spider, large)
        check(lifted.count == 1, "and nothing more comes from it")
        connected.append((2, magic))
        pad.refresh()
        check(pad.count == 2, "connected again")
        pad.stop(id!)
        check(active.isEmpty && pad.count == 0, "all stopped")
        connected = []
        check(pad.listen(handler) == nil, "a request does not wait for a trackpad")
        let waiting = pad.listen(waiting: true, handler)
        connected = [(1, builtIn)]
        pad.refresh()
        check(waiting != nil && pad.count == 1, "the settings sheet does")
        pad.stop(waiting!)
        check(active.isEmpty, "stopped")
        var frames = 0
        for cycle in 1...3 {
            guard let listening = pad.listen(waiting: true, { _, _, _ in frames += 1 }) else {
                check(false, "trackpad reconnect after focus change")
                return
            }
            clock += 1
            touch(builtIn, spider, small)
            pad.stop(listening)
            clock += 1
            touch(builtIn, spider, small)
            check(frames == cycle && active.isEmpty && pad.count == 0,
                  "trackpad focus cycle \(cycle) releases its listener and ignores late frames")
        }
    }
    static func paths() {
        check(DrawnPattern([0, 1, 2, 4]) == nil, "four points are too few")
        check(DrawnPattern([0, 1, 2, 1, 4]) == nil, "a point only once")
        check(DrawnPattern([0, 1, 2, 5, 9]) == nil, "no tenth point")
        check(DrawnPattern([0, 2, 1, 4, 7]) == nil, "nobody can jump over a free point")
        check(DrawnPattern([1, 0, 2, 5, 8]) != nil, "but over a used one")
        check(DrawnPattern.adding(8, to: [0]) == [0, 4, 8] && DrawnPattern.adding(5, to: [0]) == [0, 5], "points in between")
        check(DrawnPattern.adding(6, to: [0]) == [0, 3, 6] && DrawnPattern.adding(7, to: [0]) == [0, 7], "straight or a knight's move")
        for nodes in [[0, 1, 2, 5, 8], [8, 7, 6, 3, 0, 1, 2, 5, 4]] {
            check(DrawnPattern(code: DrawnPattern(nodes)!.code)?.nodes == nodes, "one number and back")
        }
        for code in [0, -5, 1234, 12344, 13254, 102345, Int.max] { check(DrawnPattern(code: code) == nil, "refuses \(code)") }
        for size in [FingerPoint(x: 157.8, y: 97.8), FingerPoint(x: 160, y: 115), FingerPoint(x: 105, y: 50)] {
            func at(_ x: Double, _ y: Double) -> Int? { DrawnPattern.node(at: FingerPoint(x: 0.5 + x / size.x, y: 0.5 + y / size.y), on: size) }
            for node in 0..<9 { check(DrawnPattern.node(at: DrawnPattern.centre(node, on: size), on: size) == node, "centre of \(node)") }
            let step = DrawnPattern.pitch(on: size)
            check(step <= 20 && at(0, 0) == 4 && at(-step, step) == 0 && at(step, -step) == 8, "a square in the middle")
            check(at(step / 2, 0) == nil && at(2 * step, 0) == nil && at(0, 1.45 * step) == nil, "between and outside the points")
        }
        let size = FingerPoint(x: 160, y: 100)
        check(DrawnPattern.node(at: FingerPoint(x: .nan, y: 0.5), on: size) == nil && DrawnPattern.node(at: FingerPoint(x: 1.2, y: 0.5), on: size) == nil
              && DrawnPattern.node(at: FingerPoint(x: 0.5, y: 0.5), on: FingerPoint(x: 0, y: 0)) == nil, "off the trackpad")

        var limits = SealLimits()
        check(limits.dictionary["path"] == nil && limits.dictionary["patternUnlock"] == nil, "older seals stay the same")
        limits.path = DrawnPattern([0, 1, 2, 5, 8]); limits.patternUnlock = true
        check(SealLimits(limits.dictionary) == limits, "sealed and read back")
        let copied = SealLimits(limits.withoutShape.dictionary)
        check(copied?.path == nil && copied?.patternUnlock == false, "not in copied settings")
        var bad = limits.dictionary; bad["path"] = 1234
        check(SealLimits(bad) == nil, "a damaged path refuses the seal")
    }
    static func strokes() {
        let pad = FingerPoint(x: 160, y: 100)
        // The same stroke is used again: nothing arrives between a lift and the next touch.
        var again = PatternStroke(now: 0), clock = 1.0, drawn = [[Int]]()
        for _ in 0..<2 {
            for i in 0...80 {
                clock += 0.01
                let from = DrawnPattern.centre(0, on: pad), to = DrawnPattern.centre(2, on: pad), t = min(1, max(0, Double(i - 40) / 40))
                let p = FingerPoint(x: (from.x + (to.x - from.x) * t) * pad.x, y: (from.y + (to.y - from.y) * t) * pad.y)
                if let nodes = again.update([1: p], size: pad, now: clock) { drawn.append(nodes) }
            }
            clock += 0.01
            if let nodes = again.update([:], size: pad, now: clock) { drawn.append(nodes) }
            clock += 2
        }
        check(drawn == [[0, 1, 2], [0, 1, 2]], "drawn again after a pause")
        func at(_ node: Int) -> FingerPoint {
            let c = DrawnPattern.centre(node, on: pad)
            return FingerPoint(x: c.x * pad.x, y: c.y * pad.y)
        }
        /// Rests, then passes the points with a frame every 10 ms, then lifts.
        func draw(_ nodes: [Int], rest: Double = 0.4, frames: Int = 12, second: Bool = false, graze: Bool = false, pause: Double = 0, start: Double = 1) -> [Int]? {
            var stroke = PatternStroke(now: 0), t = start, result: [Int]?
            func step(_ c: [Int: FingerPoint], _ dt: Double = 0.01) { t += dt; result = stroke.update(c, size: pad, now: t) ?? result }
            step([:])
            for _ in 0..<Int(rest / 0.01) { step([7: at(nodes[0])]) }
            if pause > 0 { step([7: at(nodes[0])], pause) }
            for (a, b) in zip(nodes, nodes.dropFirst()) {
                for i in 1...frames {
                    let f = Double(i) / Double(frames), p = at(a), q = at(b)
                    let here = FingerPoint(x: p.x + (q.x - p.x) * f, y: p.y + (q.y - p.y) * f)
                    step(second && i >= 5 || graze && i == 5 ? [7: here, 8: at(4)] : [7: here])
                }
            }
            step([:])
            return result
        }
        check(draw([0, 1, 2, 5, 8]) == [0, 1, 2, 5, 8], "drawn")
        check(draw([0, 2, 8], frames: 1) == [0, 1, 2, 5, 8], "a fast finger skips no point")
        check(draw([0, 1, 2, 5, 8], rest: 0.1) == nil, "moving the pointer is no pattern")
        check(draw([0, 1, 2, 5, 8], second: true) == nil, "a second finger ends it")
        check(draw([0, 1, 2, 5, 8], graze: true) == [0, 1, 2, 5, 8], "a brief brush beside it does not")
        /// Moves 4 mm at `after` seconds from touching down, then rests and draws.
        func rolls(after: Double) -> Bool {
            var stroke = PatternStroke(now: 0), t = 1.0
            let first = at(0), moved = FingerPoint(x: first.x + 4, y: first.y)
            _ = stroke.update([:], size: pad, now: t)
            for i in 1...50 { t += 0.01; _ = stroke.update([1: Double(i) * 0.01 < after ? first : moved], size: pad, now: t) }
            return stroke.drawing
        }
        check(rolls(after: 0.05), "a landing finger may roll")
        check(!rolls(after: 0.2), "a later move is the pointer")
        check(draw([0, 1, 2, 5, 8], pause: 0.5) == nil, "after a gap the finger has to lift")
        check(draw([4]) == nil, "resting alone is nothing")
        let beside = FingerPoint(x: DrawnPattern.centre(0, on: pad).x - 9 / pad.x, y: DrawnPattern.centre(0, on: pad).y)
        check(DrawnPattern.node(at: beside, on: pad) == nil && DrawnPattern.node(at: beside, on: pad, within: PatternStroke.startReach) == 0,
              "the first point takes a finger from further off")
        var stroke = PatternStroke(now: 0), t = 0.02
        while t < 1 { check(stroke.update([1: at(0)], size: pad, now: t) == nil, "resting"); t += 0.01 }
        check(!stroke.drawing, "a finger already down does not count")
        _ = stroke.update([:], size: pad, now: t)
        for i in 1...40 { _ = stroke.update([1: at(0)], size: pad, now: t + Double(i) * 0.01) }
        check(stroke.drawing && stroke.nodes == [0], "after lifting it does")
        _ = stroke.update([2: at(0)], size: pad, now: t + 0.41)
        check(!stroke.drawing, "another finger is not the same one")
        check(stroke.update([:], size: FingerPoint(x: 0, y: 0), now: t + 0.42) == nil, "no size")
    }
    static func engine() {
        var limits = SealLimits()
        limits.shape = FingerShape(spider)
        var policy = DaemonPolicy(enrolled: [[1]], liveness: false)
        policy.limits = limits
        var source: Placements?, opened = 0, broken = false, asked = 0, approve = true, present = true, intact = true, leaves = false
        var clock = 1000.0
        func daemon(_ policy: DaemonPolicy, hud: DaemonHUDSession? = nil) -> Daemon {
            var deps = DaemonDependencies(
                protectedInstall: { intact }, snapshot: { policy }, userPolicy: { policy },
                capture: { _, _ in if broken { throw CoreError.invalid("camera") }; return Nobody() },
                turn: { _, _ in 1 }, peer: { _, _, _ in asked += 1; if leaves { present = false }; return approve },
                helperDirectory: URL(fileURLWithPath: "/nonexistent"), hud: { _, _, _ in hud })
            deps.fingers = {
                check($0 == policy.limits.shape?.points.count && $1 == (policy.limits.path != nil), "asks for what is enrolled")
                opened += 1
                return source
            }
            deps.now = { clock }
            deps.atTheMac = { _ in present }
            return Daemon(dependencies: deps)
        }
        func ask(_ engine: Daemon, _ rows: [[FingerPoint]], _ verb: String = "VERIFY_SUDO") -> String {
            source = Placements(rows)
            return engine.handle(verb, euid: verb.hasPrefix("VERIFY_DIALOG") ? getuid() : 0)
        }
        let engine = daemon(policy)
        check(ask(engine, [relaxed, spider]) == "OK", "the shape approves sudo after one miss")
        check(source!.closed, "the trackpad is closed")
        for verb in ["VERIFY_AUTHZ system.preferences\tSettings", "VERIFY_DIALOG admin", "VERIFY_DIALOG system"] {
            check(ask(engine, [spider], verb) == "OK", verb)
        }
        source = Placements([spider])
        check(engine.handle("VERIFY_SUDO", euid: 0, disconnected: { true }) != "OK" , "Touch ID or the password was first")
        check(ask(engine, [spider]) == "OK", "and the next request works")
        broken = true
        let screen = Screen()
        check(ask(daemon(policy, hud: screen), [relaxed, spider]) == "OK", "without a camera")
        check(screen.seen == ["PATTERNS S", "SHAPE", "SHAPE_WRONG"] && screen.last == "SHAPE_OK", "the HUD says what happens")

        opened = 0
        for verb in ["VERIFY_LOCK", "VERIFY", "VERIFY_DIALOG keychain", "VERIFY_DIALOG admin-pin", "VERIFY_DIALOG system-panel", "VERIFY_DIALOG", "VERIFY_DIALOG other"] {
            check(ask(engine, [spider], verb) != "OK", "never for \(verb)")
        }
        check(engine.handle("VERIFY_TOKEN", euid: getuid()) != "OK", "never for a signature")
        check(engine.handle("DIAGNOSE face", euid: getuid()) != "MATCH", "never as a face test")
        present = false
        check(ask(engine, [spider]) != "OK", "never with the session locked or away")
        present = true
        var none = policy; none.limits.shape = nil
        check(ask(daemon(none), [spider]) != "OK", "off by default")
        check(opened == 0, "the trackpad is not even read for those")

        // Three wrong shapes end a request; the fifth pauses the shape at once.
        for failures in [0, 5, 20] {
            var strict = policy; strict.limits.failures = failures
            let engine = daemon(strict)
            check(ask(engine, [relaxed, relaxed, relaxed, spider]) != "OK", "no fourth try")
            check(ask(engine, [relaxed, relaxed, spider]) != "OK", "the fifth miss pauses before the next try")
            opened = 0
            check(ask(engine, [spider]) != "OK" && opened == 0, "paused, limit \(failures)")
            clock += 119
            check(ask(engine, [spider]) != "OK", "still paused")
            clock += 2
            check(ask(engine, [relaxed, relaxed, relaxed]) != "OK", "after the pause")
            _ = ask(engine, [relaxed, relaxed])
            clock += 121
            check(ask(engine, [spider]) != "OK", "the second pause is longer")
            clock += 121
            check(ask(engine, [spider]) == "OK", "and ends")
            check(ask(engine, [spider]) == "OK", "a right shape clears it")
        }
        // A drawn path next to the shape: either one answers, and they share the tries.
        let drawn = DrawnPattern([0, 1, 2, 5, 8])!
        var both = policy; both.limits.path = drawn
        var only = both; only.limits.shape = nil
        func draw(_ engine: Daemon, _ rows: [PatternEntry], _ verb: String = "VERIFY_SUDO") -> String {
            source = Placements(rows)
            return engine.handle(verb, euid: verb.hasPrefix("VERIFY_DIALOG") ? getuid() : 0)
        }
        let right = PatternEntry.path(drawn.nodes), wrong = PatternEntry.path([0, 1, 2, 5, 4])
        for lid in [false, true] {
            broken = lid
            check(draw(daemon(both), [right]) == "OK" && draw(daemon(both), [.shape(spider)]) == "OK", "either one")
            check(draw(daemon(only), [wrong, right]) == "OK", "the path alone, after a miss")
            check(draw(daemon(only), [.shape(spider)]) != "OK", "a shape that is not set")
            check(draw(daemon(policy), [right]) != "OK", "a path that is not set")
            check(draw(daemon(both), [wrong, .shape(relaxed), wrong, right]) != "OK", "tries are shared")
            check(draw(daemon(both), Array(repeating: .path([0, 1, 2]), count: 9) + [right]) == "OK", "too short is no try")
        }
        let guide = Screen()
        check(draw(daemon(both, hud: guide), [right]) == "OK" && guide.seen.first == "PATTERNS SP", "the HUD knows both")
        // The lock screen only once it was allowed, and nothing else with it.
        present = false
        for lid in [false, true] {
            broken = lid
            opened = 0
            check(draw(daemon(both), [right], "VERIFY_LOCK") != "OK" && opened == 0, "never unlocks unless allowed")
            var unlock = both; unlock.limits.patternUnlock = true
            check(draw(daemon(unlock), [right], "VERIFY_LOCK") == "OK", "a path unlocks")
            check(draw(daemon(unlock), [.shape(spider)], "VERIFY_LOCK") == "OK", "a shape unlocks")
            opened = 0
            check(draw(daemon(unlock), [right]) != "OK" && draw(daemon(unlock), [right], "VERIFY") != "OK" && opened == 0, "nothing else while locked")
            unlock.limits.path = nil; unlock.limits.shape = nil
            check(draw(daemon(unlock), [right], "VERIFY_LOCK") != "OK" && opened == 0, "allowed without a pattern")
        }
        (present, broken) = (true, false)

        // The other Mac is still asked, and another request can use the camera meanwhile.
        policy.peerRequired = true
        for lid in [false, true] {
            broken = lid
            (asked, approve) = (0, true)
            check(ask(daemon(policy), [spider]) == "OK" && asked == 1, "peer approval stays")
            approve = false
            let refused = daemon(policy)
            check(ask(refused, [spider]) == "FAIL", "a denied peer refuses")
            approve = true
            check(ask(refused, [spider]) == "OK", "the camera slot is free again")
        }
        // Locked while the other Mac was deciding.
        leaves = true
        check(ask(daemon(policy), [spider]) == "FAIL", "not after the screen locked")
        (leaves, present) = (false, true)
        // Strict face settings next to a shape: the face alone stays strict, the shape is its own answer.
        policy.peerRequired = false
        policy.liveness = true
        policy.limits.adminTurn = true; policy.limits.blink = true; policy.limits.gaze = true; policy.limits.quickWindow = 10
        for lid in [false, true] {
            broken = lid
            check(ask(daemon(policy), [spider]) == "OK", "with every face check on")
            check(ask(daemon(policy), []) != "OK", "and no shape, no approval")
        }
        policy.peerRequired = true
        let cancelling = Screen(); cancelling.cancelled = true
        check(ask(daemon(policy, hud: cancelling), [spider]) == "CANCEL", "a cancel wins")
    }
}
