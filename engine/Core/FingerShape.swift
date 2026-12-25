import Darwin
import Foundation

// Beta: a hand shape held on the trackpad answers a request instead of the face. Compared in
// millimetres, so the size of the hand counts. A shape can be watched and copied: weaker than
// the face, which is why it is off by default and never unlocks the screen, signs or opens a keychain.

extension FingerShape {
    static let fingerTolerance = 8.0, meanTolerance = 5.5
    static let maximumTurn = 20.0 * .pi / 180

    /// Fingers in a row or close together look like any resting hand: refused when enrolling.
    static let minimumDepth = 8.0, minimumRadius = 22.0
    var distinctive: Bool {
        let p = points, n = Double(p.count)
        let xx = p.reduce(0) { $0 + $1.x * $1.x } / n, yy = p.reduce(0) { $0 + $1.y * $1.y } / n
        let xy = p.reduce(0) { $0 + $1.x * $1.y } / n
        // Spread along the narrow axis, and overall.
        let narrow = (xx + yy) / 2 - (((xx - yy) / 2) * ((xx - yy) / 2) + xy * xy).squareRoot()
        return max(0, narrow).squareRoot() >= Self.minimumDepth && (xx + yy).squareRoot() >= Self.minimumRadius
            && distanceFromRest >= Self.minimumFromRest
    }

    /// A relaxed right hand, thumb first. Anyone's hand lands close to this without trying.
    static let resting: [FingerPoint] = [(30, 25), (45, 60), (62, 68), (80, 64), (97, 52)].map { FingerPoint(x: $0.0, y: $0.1) }
    static let minimumFromRest = 7.0
    /// Mean millimetres to the nearest relaxed hand: either hand, any size, any finger left out.
    var distanceFromRest: Double {
        let count = points.count
        guard count <= Self.resting.count else { return .infinity }
        var nearest = Double.infinity
        for mirror in [1.0, -1.0] {
            let hand = Self.resting.map { FingerPoint(x: $0.x * mirror, y: $0.y) }
            let hands = count == hand.count ? [hand] : hand.indices.map { skip in hand.indices.filter { $0 != skip }.map { hand[$0] } }
            for reference in hands { nearest = min(nearest, Self.distance(points, Self.centred(reference))) }
        }
        return nearest
    }
    /// Both centred. The best pairing, with a limited turn and a hand 0.8 to 1.25 times the size.
    private static func distance(_ target: [FingerPoint], _ hand: [FingerPoint]) -> Double {
        let size = target.reduce(0) { $0 + $1.x * $1.x + $1.y * $1.y }, own = hand.reduce(0) { $0 + $1.x * $1.x + $1.y * $1.y }
        var best = Double.infinity, used = [Bool](repeating: false, count: hand.count)
        func search(_ t: Int, _ dot: Double, _ cross: Double) {
            guard t < target.count else {
                let turn = min(max(atan2(cross, dot), -maximumTurn), maximumTurn)
                let along = dot * cos(turn) + cross * sin(turn)
                let scale = min(max(along / own, 0.8), 1.25)
                best = min(best, max(0, size + scale * scale * own - 2 * scale * along) / Double(target.count))
                return
            }
            for i in hand.indices where !used[i] {
                used[i] = true
                search(t + 1, dot + hand[i].x * target[t].x + hand[i].y * target[t].y,
                       cross + hand[i].x * target[t].y - hand[i].y * target[t].x)
                used[i] = false
            }
        }
        search(0, 0, 0)
        return best.squareRoot()
    }

    /// Fingers are not told apart by the trackpad, so every pairing is tried, with a free position
    /// and a limited rotation. Returns `placed` in this shape's order and frame when it fits.
    func aligned(_ placed: [FingerPoint]) -> [FingerPoint]? {
        let target = points
        guard placed.count == target.count, placed.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let centred = Self.centred(placed)
        // Never so wide that a finger could stand for its neighbour.
        let allowed = target.indices.map { i in
            target.indices.filter { $0 != i }.reduce(Self.fingerTolerance) {
                min($0, 0.45 * hypot(target[i].x - target[$1].x, target[i].y - target[$1].y))
            }
        }
        var best: (error: Double, points: [FingerPoint])?
        var order = [Int](), used = [Bool](repeating: false, count: centred.count)
        func search() {
            guard order.count == target.count else {
                for i in centred.indices where !used[i] {
                    used[i] = true; order.append(i)
                    search()
                    order.removeLast(); used[i] = false
                }
                return
            }
            var dot = 0.0, cross = 0.0
            for (t, i) in zip(target, order) {
                dot += centred[i].x * t.x + centred[i].y * t.y
                cross += centred[i].x * t.y - centred[i].y * t.x
            }
            let angle = min(max(atan2(cross, dot), -Self.maximumTurn), Self.maximumTurn)
            let c = cos(angle), s = sin(angle)
            let turned = order.map { i in
                FingerPoint(x: centred[i].x * c - centred[i].y * s, y: centred[i].x * s + centred[i].y * c)
            }
            let gaps = zip(target, turned).map { hypot($0.x - $1.x, $0.y - $1.y) }
            let mean = (gaps.reduce(0) { $0 + $1 * $1 } / Double(gaps.count)).squareRoot()
            guard zip(gaps, allowed).allSatisfy({ $0 <= $1 }), mean <= Self.meanTolerance,
                  mean < best?.error ?? .infinity else { return }
            best = (mean, turned)
        }
        search()
        return best?.points
    }

    func matches(_ placed: [FingerPoint]) -> Bool { aligned(placed) != nil }

    /// The average of several placements, or nil when they do not all agree with each other.
    static func enroll(_ samples: [[FingerPoint]]) -> FingerShape? {
        guard let first = samples.first.flatMap({ FingerShape($0) }) else { return nil }
        let rows = samples.compactMap { first.aligned($0) }
        guard rows.count == samples.count else { return nil }
        let average = first.points.indices.map { i in
            FingerPoint(x: rows.reduce(0) { $0 + $1[i].x } / Double(rows.count),
                        y: rows.reduce(0) { $0 + $1[i].y } / Double(rows.count))
        }
        guard let shape = FingerShape(average), shape.distinctive, samples.allSatisfy(shape.matches) else { return nil }
        return shape
    }
}

/// Turns trackpad frames into deliberate placements: the fingers have to rest still together, and
/// all lift before the next one counts. Fingers already resting at the start, and fingers that
/// scrolled or swiped before they stopped, never count.
struct FingerHold {
    static let duration: TimeInterval = 0.6, drift = 4.0, travel = 10.0
    /// Frames arrive about every 10 ms while anything touches. A longer gap starts the hold over; it
    /// does not prove a lift, only an empty frame does.
    static let gap: TimeInterval = 0.25
    /// A contact flickering out, or a brush beside the hand, this briefly does not restart the hold.
    static let flicker: TimeInterval = 0.05
    private let began: TimeInterval
    /// The only number of fingers that matters, once a shape is known: one landing late is no miss.
    private var count: Int?
    private var last: TimeInterval?
    private var armed = true
    private var since: TimeInterval = 0
    private var landed: [Int: FingerPoint] = [:]
    private var anchor: [Int: FingerPoint] = [:]
    private var sum: [Int: FingerPoint] = [:]
    private var frames = 0.0
    private var changed: TimeInterval?
    private(set) var progress = 0.0

    init(now: TimeInterval, count: Int? = nil) { (began, self.count) = (now, count) }

    /// All fingers have to lift before anything counts again.
    var needsLift: Bool { !armed }

    mutating func expect(_ count: Int) { self.count = count }

    mutating func update(_ contacts: [Int: FingerPoint], now: TimeInterval) -> [FingerPoint]? {
        if let last { if now - last > Self.gap { anchor = [:] } }
        else if now - began < 0.15, !contacts.isEmpty { armed = false }
        last = now
        guard !contacts.isEmpty else {
            (armed, landed, anchor, changed, progress) = (true, [:], [:], nil, 0)
            return nil
        }
        for (id, p) in contacts {
            let start = landed[id] ?? p
            landed[id] = start
            if hypot(start.x - p.x, start.y - p.y) > Self.travel { armed = false }
        }
        // Only while a hold is under way, and only with every held finger or all but one of them.
        if progress > 0, contacts.count != anchor.count,
           Set(contacts.keys).symmetricDifference(anchor.keys).count == 1 {
            if changed == nil { changed = now }
            if now - (changed ?? now) < Self.flicker { return nil }
        }
        changed = nil
        let still = contacts.count == anchor.count && contacts.allSatisfy { id, p in
            anchor[id].map { hypot($0.x - p.x, $0.y - p.y) <= Self.drift } ?? false
        }
        if !still { (anchor, since, sum, frames) = (contacts, now, [:], 0) }
        guard armed, count.map({ $0 == contacts.count }) ?? FingerShape.counts.contains(contacts.count) else {
            progress = 0
            return nil
        }
        for (id, p) in contacts {
            sum[id] = FingerPoint(x: (sum[id]?.x ?? 0) + p.x, y: (sum[id]?.y ?? 0) + p.y)
        }
        frames += 1
        progress = min(1, (now - since) / Self.duration)
        guard progress >= 1 else { return nil }
        (armed, progress) = (false, 0)
        // The mean of the whole hold, not wherever the last frame happened to be.
        return sum.sorted { $0.key < $1.key }.map { FingerPoint(x: $0.value.x / frames, y: $0.value.y / frames) }
    }
}

/// Raw contacts of every trackpad. macOS has no public call for touches outside the front window, so
/// this uses MultitouchSupport, looked up at run time: without it, or with frames that do not look
/// as expected, the feature is simply unavailable and the face goes on alone.
final class Trackpad {
    typealias Handler = (_ device: UInt, _ contacts: [Int: FingerPoint], _ size: FingerPoint) -> Void
    static let shared = Trackpad()

    private typealias Callback = @convention(c) (UnsafeRawPointer?, UnsafeRawPointer?, Int32, Double, Int32) -> Int32

    /// The private calls, replaceable in tests.
    struct Driver {
        /// Every connected device, with an identifier that stays the same between calls.
        var devices: () -> [(id: UInt64, device: AnyObject)]
        /// Millimetres; nil for anything too small for a hand (a mouse, a Touch Bar).
        var size: (AnyObject) -> FingerPoint?
        var start: (AnyObject) -> Bool
        var stop: (AnyObject) -> Void
    }

    private struct Running {
        let device: AnyObject, size: FingerPoint
        var started = ProcessInfo.processInfo.systemUptime
        var stamp = -Double.infinity
    }

    private let driver: Driver?
    /// Starting and stopping, never held by the callback; `lock` guards what the callback reads.
    private let control = NSLock(), lock = NSLock()
    /// By identifier, and by the address the callback gets.
    private var devices: [UInt64: UInt] = [:]
    private var running: [UInt: Running] = [:]
    private var handlers: [UUID: Handler] = [:]
    private var timer: DispatchSourceTimer?

    init(driver: Driver? = Trackpad.native) { self.driver = driver }

    /// Trackpads being read now: built in, Magic Trackpad or both.
    var count: Int { lock.withLock { running.count } }
    /// When this trackpad began to be read: later than its listeners for one connected meanwhile.
    func started(_ key: UInt) -> TimeInterval? { lock.withLock { running[key]?.started } }

    /// Called on the trackpad's own thread, for every connected trackpad; `device` tells them apart.
    /// Nil when none can be read, unless `waiting` for one to be connected.
    func listen(waiting: Bool = false, _ handler: @escaping Handler) -> UUID? {
        control.lock()
        defer { control.unlock() }
        guard driver != nil else { return nil }
        let id = UUID()
        lock.withLock { handlers[id] = handler }
        update()
        guard waiting || count > 0 else {
            lock.withLock { handlers[id] = nil }
            stopIfIdle()
            return nil
        }
        if timer == nil {
            // Listing takes well under a millisecond, and only while something listens.
            let source = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
            source.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            source.setEventHandler { [weak self] in self?.refresh() }
            source.resume()
            timer = source
        }
        return id
    }

    func stop(_ id: UUID) {
        control.lock()
        defer { control.unlock() }
        lock.withLock { handlers[id] = nil }
        stopIfIdle()
    }

    /// Picks up a trackpad connected, or gone, while listening.
    func refresh() {
        control.lock()
        defer { control.unlock() }
        guard lock.withLock({ !handlers.isEmpty }) else { return }
        update()
    }

    private func stopIfIdle() {
        guard lock.withLock({ handlers.isEmpty }) else { return }
        timer?.cancel()
        timer = nil
        for key in devices.values { remove(key) }
        devices = [:]
    }

    private func update() {
        guard let driver else { return }
        let found = driver.devices()
        for (id, key) in devices where !found.contains(where: { $0.id == id }) {
            devices[id] = nil
            remove(key)
        }
        for (id, device) in found where devices[id] == nil {
            guard let size = driver.size(device) else { continue }
            let key = Self.key(device)
            lock.withLock { running[key] = Running(device: device, size: size) }
            if driver.start(device) {
                devices[id] = key
                // Starting can take a while: what counts is when it can first report a finger.
                lock.withLock { running[key]?.started = ProcessInfo.processInfo.systemUptime }
            } else { lock.withLock { running[key] = nil } }
        }
    }

    private func remove(_ key: UInt) {
        let (gone, handlers) = lock.withLock { (running.removeValue(forKey: key), Array(self.handlers.values)) }
        guard let gone else { return }
        driver?.stop(gone.device)
        // Its fingers are gone with it: nothing may keep waiting for them to lift.
        for handler in handlers { handler(key, [:], gone.size) }
    }

    /// One frame of one trackpad.
    func deliver(_ key: UInt, _ touches: UnsafeRawPointer?, count: Int, timestamp: Double) {
        let (size, handlers) = lock.withLock { () -> (FingerPoint?, [Handler]) in
            // A frame delivered again is not a finger that is still there.
            guard let device = running[key], timestamp > device.stamp else { return (nil, []) }
            running[key]?.stamp = timestamp
            return (device.size, Array(self.handlers.values))
        }
        guard let size, let contacts = Self.contacts(touches, count: count, timestamp: timestamp, size: size) else { return }
        for handler in handlers { handler(key, contacts, size) }
    }

    static func key(_ device: AnyObject) -> UInt { UInt(bitPattern: pointer(device)) }

    private static let callback: Callback = { device, touches, count, timestamp, _ in
        if let device { Trackpad.shared.deliver(UInt(bitPattern: device), touches, count: Int(count), timestamp: timestamp) }
        return 0
    }

    private static let native: Driver? = {
        guard let library = dlopen(
            "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
            let list = dlsym(library, "MTDeviceCreateList"), let identify = dlsym(library, "MTDeviceGetDeviceID"),
            let measure = dlsym(library, "MTDeviceGetSensorSurfaceDimensions"),
            let register = dlsym(library, "MTRegisterContactFrameCallback"),
            let unregister = dlsym(library, "MTUnregisterContactFrameCallback"),
            let start = dlsym(library, "MTDeviceStart"), let stop = dlsym(library, "MTDeviceStop")
        else { return nil }
        typealias Register = @convention(c) (UnsafeRawPointer, Callback) -> Void
        let createList = unsafeBitCast(list, to: (@convention(c) () -> Unmanaged<CFArray>?).self)
        let deviceID = unsafeBitCast(identify, to: (@convention(c) (UnsafeRawPointer, UnsafeMutablePointer<UInt64>) -> Int32).self)
        let dimensions = unsafeBitCast(measure, to: (@convention(c) (UnsafeRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32).self)
        let add = unsafeBitCast(register, to: Register.self), drop = unsafeBitCast(unregister, to: Register.self)
        let begin = unsafeBitCast(start, to: (@convention(c) (UnsafeRawPointer, Int32) -> Int32).self)
        let end = unsafeBitCast(stop, to: (@convention(c) (UnsafeRawPointer) -> Int32).self)
        return Driver(
            devices: {
                ((createList()?.takeRetainedValue() as [AnyObject]?) ?? []).compactMap { device in
                    withExtendedLifetime(device) {
                        var id: UInt64 = 0
                        return deviceID(pointer(device), &id) == 0 ? (id, device) : nil
                    }
                }
            },
            size: { device in
                withExtendedLifetime(device) {
                    var width: Int32 = 0, height: Int32 = 0
                    // Hundredths of a millimetre.
                    guard dimensions(pointer(device), &width, &height) == 0,
                          (6000...40000).contains(width), (4000...40000).contains(height) else { return nil }
                    return FingerPoint(x: Double(width) / 100, y: Double(height) / 100)
                }
            },
            start: { device in
                withExtendedLifetime(device) {
                    add(pointer(device), callback)
                    if begin(pointer(device), 0) == 0 { return true }
                    drop(pointer(device), callback)
                    return false
                }
            },
            stop: { device in
                withExtendedLifetime(device) {
                    drop(pointer(device), callback)
                    _ = end(pointer(device))
                }
            })
    }()

    private static func pointer(_ device: AnyObject) -> UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(device).toOpaque())
    }

    static let stride = 96
    /// One record per contact: time at 8, path at 16, state at 20, position (0...1) at 32 and 36.
    /// Any value that does not fit drops the frame: the layout is not documented.
    static func contacts(_ touches: UnsafeRawPointer?, count: Int, timestamp: Double, size: FingerPoint) -> [Int: FingerPoint]? {
        guard (0...20).contains(count) else { return nil }
        guard count > 0 else { return [:] }
        guard let touches else { return nil }
        var result: [Int: FingerPoint] = [:]
        for i in 0..<count {
            let row = touches + i * stride
            let time = row.loadUnaligned(fromByteOffset: 8, as: Double.self)
            let path = row.loadUnaligned(fromByteOffset: 16, as: Int32.self)
            let state = row.loadUnaligned(fromByteOffset: 20, as: Int32.self)
            let x = row.loadUnaligned(fromByteOffset: 32, as: Float.self)
            let y = row.loadUnaligned(fromByteOffset: 36, as: Float.self)
            guard time == timestamp, (0...7).contains(state), x.isFinite, y.isFinite,
                  (-0.2...1.2).contains(x), (-0.2...1.2).contains(y), result[Int(path)] == nil else { return nil }
            // 3 and 4: landing and touching. The others hover or leave.
            if state == 3 || state == 4 {
                result[Int(path)] = FingerPoint(x: Double(x) * size.x, y: Double(y) * size.y)
            }
        }
        return result
    }
}

/// Held by the app while its recording or test sheet is open, so that the same fingers do not also
/// answer a request waiting elsewhere. A file lock: it goes away with the app, even after a crash.
enum FingerShapeSheetLock {
    static let name = "finger-shape.lock"
    static func take(in directory: String) -> Int32? {
        // Before the first enrollment the folder may not be there yet.
        try? FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory + "/" + name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        // Only `isHeld` ever takes it alone, for an instant: try again rather than fail the sheet.
        for _ in 0..<50 {
            if flock(fd, LOCK_SH | LOCK_NB) == 0 { return fd }
            guard errno == EWOULDBLOCK || errno == EINTR else { break }
            usleep(1000)
        }
        close(fd)
        return nil
    }
    static func isHeld(in directory: String) -> Bool {
        let fd = open(directory + "/" + name, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        // No file: no sheet was ever open. Any other failure says nothing, so the shape is not taken.
        guard fd >= 0 else { return errno != ENOENT }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0
    }
}

/// What one request reads: finished shapes and paths, in order.
protocol FingerShapeSource: AnyObject {
    /// A shape is being held or a path drawn now.
    var touching: Bool { get }
    func next() -> PatternEntry?
    func close()
}

final class FingerShapeReader: FingerShapeSource {
    private struct Hand {
        /// The start of the trackpad it belongs to: one connected again starts over.
        let started: TimeInterval
        var hold: FingerHold?
        var stroke: PatternStroke?
    }
    private let lock = NSLock()
    private let count: Int?, drawn: Bool
    private var hands: [UInt: Hand] = [:]
    private var finished: [PatternEntry] = []
    private var lastTouch: TimeInterval?
    private var id: UUID?
    private var closed = false
    private var began: TimeInterval = 0

    /// Asked as an entry finishes: true leaves it to the app's own sheet.
    private let ignored: () -> Bool

    /// `count`: fingers of the enrolled shape, nil without one. `drawn`: a path is enrolled.
    init?(count: Int?, drawn: Bool, ignored: @escaping () -> Bool = { false }) {
        (self.count, self.drawn, self.ignored) = (count, drawn, ignored)
        let listener = Trackpad.shared.listen { [weak self] device, contacts, size in self?.receive(device, contacts, size) }
        guard let listener else { return nil }
        lock.withLock { (id, began) = (listener, ProcessInfo.processInfo.systemUptime) }
    }
    private func receive(_ device: UInt, _ contacts: [Int: FingerPoint], _ size: FingerPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        // Gone: its last, empty frame.
        guard let started = Trackpad.shared.started(device) else { lock.withLock { hands[device] = nil }; return }
        lock.withLock {
            guard !closed else { return }
            // A frame during the start counts as resting: `began` is not set yet. So do fingers
            // already on a trackpad that was connected during the request.
            let start = max(began == 0 ? now : began, started)
            var hand = hands[device].flatMap { $0.started == started ? $0 : nil }
                ?? Hand(started: started, hold: count.map { FingerHold(now: start, count: $0) },
                        stroke: drawn ? PatternStroke(now: start) : nil)
            if let placed = hand.hold?.update(contacts, now: now), !ignored() { finished.append(.shape(placed)) }
            if let nodes = hand.stroke?.update(contacts, size: size, now: now), !ignored() { finished.append(.path(nodes)) }
            if (hand.hold?.progress ?? 0) > 0 || (hand.stroke?.progress(now) ?? 0) > 0 { lastTouch = now }
            hands[device] = hand
        }
    }
    var touching: Bool {
        lock.withLock { lastTouch.map { ProcessInfo.processInfo.systemUptime - $0 < FingerHold.gap } ?? false }
    }
    func next() -> PatternEntry? { lock.withLock { finished.isEmpty ? nil : finished.removeFirst() } }
    func close() {
        let listener = lock.withLock { () -> UUID? in
            defer { id = nil }
            closed = true
            return id
        }
        // Never on the trackpad's own thread, which may hold the last reference; and an answer
        // does not wait for the device to stop.
        if let listener { DispatchQueue.global(qos: .utility).async { Trackpad.shared.stop(listener) } }
    }
    deinit { close() }
}
