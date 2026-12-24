import Foundation

/// Consecutive scans that saw someone else (or a picture): after a few, Face ID pauses and only the
/// password or Touch ID is left, as Apple does. A match clears it. How many and how long: SealLimits.
struct FailureLimit: Codable, Equatable {
    static let window: TimeInterval = 600
    private var count = 0
    /// The same scans, not forgotten by a pause and counted even when none is set.
    private var doubts = 0
    private var last: TimeInterval = 0
    private var until: TimeInterval = 0
    func paused(_ now: TimeInterval) -> Bool { now < until }
    /// As read from a file: no longer than the longest pause, whatever the file says.
    func restored(_ now: TimeInterval) -> FailureLimit {
        var kept = self
        (kept.count, kept.doubts) = (max(0, min(count, 20)), max(0, min(doubts, 20)))
        kept.last = min(last, now)
        kept.until = min(until, now + TimeInterval(SealLimits.pauseRange.upperBound * 60))
        return kept
    }
    func stricter(_ other: FailureLimit) -> FailureLimit {
        var both = self
        (both.count, both.doubts) = (max(count, other.count), max(doubts, other.doubts))
        (both.last, both.until) = (max(last, other.last), max(until, other.until))
        return both
    }
    /// Someone else was seen, more than once since the last match: the next one has to prove more.
    var doubtful: Bool { doubts >= 2 }
    /// Not clearly someone else, but close to the bar for a whole scan: no pause, only doubt.
    mutating func hovered() { doubts = min(doubts + 1, 20) }
    mutating func matched() { self = FailureLimit() }
    mutating func failed(_ now: TimeInterval, _ limits: SealLimits) {
        if now - last > Self.window { count = 0 }
        (count, doubts, last) = (count + 1, min(doubts + 1, 20), now)
        if limits.failures > 0 && count >= limits.failures {
            until = now + TimeInterval(limits.pauseMinutes * 60)
            count = 0
        }
    }
}

/// What a scan did. The engine reports it; MugshotHelper keeps the count, so that nothing else can
/// put an older or an empty one in its place.
enum FailureEvent: String, CaseIterable { case began, ended, faceMatched, faceFailed, faceHovered, shapeMatched, shapeFailed }

struct FailureState: Codable, Equatable {
    var face = FailureLimit(), shape = FailureLimit()
    var shapePauses = 0
    /// The scan that began and did not end yet. Still there when the next one begins: its engine was
    /// killed, maybe because it was about to fail.
    var open: String?
    /// The last event taken, sent again when its answer was lost.
    var last: String?

    func restored(_ now: TimeInterval) -> FailureState {
        FailureState(face: face.restored(now), shape: shape.restored(now), shapePauses: max(0, min(shapePauses, 6)), open: open, last: last)
    }
    func stricter(_ other: FailureState) -> FailureState {
        FailureState(face: face.stricter(other.face), shape: shape.stricter(other.shape),
                     shapePauses: max(shapePauses, other.shapePauses), open: open ?? other.open, last: last)
    }
    /// The end of one scan never closes another.
    mutating func apply(_ event: FailureEvent, scan: String, now: TimeInterval, limits: SealLimits) {
        if ![.began, .shapeMatched, .shapeFailed].contains(event), open == scan { open = nil }
        switch event {
        case .began:
            if open != nil && open != scan { face.failed(now, limits) }
            open = scan
        case .ended: break
        case .faceMatched: face.matched()
        case .faceFailed: face.failed(now, limits)
        case .faceHovered: face.hovered()
        case .shapeMatched:
            shapePauses = 0
            shape.matched()
        case .shapeFailed:
            // Never more than five, even when faces have more or never pause; each pause is longer.
            var own = limits
            own.failures = limits.failures == 0 ? 5 : min(limits.failures, 5)
            own.pauseMinutes = min(60, limits.pauseMinutes << min(shapePauses, 6))
            shape.failed(now, own)
            if shape.paused(now) { shapePauses = min(shapePauses + 1, 6) }
        }
    }
}

/// The state in a file, valid until the Mac restarts (times count from there).
struct FailureRecord: Codable {
    var boot: String, state: FailureState
    static let sizeLimit = 4096
    static let boot: String = {
        var text = [CChar](repeating: 0, count: 64), size = 64
        return sysctlbyname("kern.bootsessionuuid", &text, &size, nil, 0) == 0 ? String(cString: text) : ""
    }()
    static func encode(_ state: FailureState) -> Data? {
        boot.isEmpty ? nil : try? JSONEncoder().encode(FailureRecord(boot: boot, state: state))
    }
    static func decode(_ data: Data) -> FailureState? {
        guard !boot.isEmpty, data.count <= sizeLimit, let saved = try? JSONDecoder().decode(FailureRecord.self, from: data),
              saved.boot == boot else { return nil }
        return saved.state
    }

    /// Next to the seal: written by root only, read by its account.
    static func path(_ uid: uid_t, in directory: String = "/Library/Application Support/Mugshot") -> String { "\(directory)/failures-\(uid).json" }
    /// Only a regular file of `owner` that nobody else can write.
    static func read(_ path: String, owner: uid_t = 0) -> FailureState? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == owner, info.st_mode & 0o022 == 0,
              info.st_size > 0, info.st_size <= Int64(sizeLimit) else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        guard Darwin.read(fd, &bytes, bytes.count) == bytes.count else { return nil }
        return decode(Data(bytes))
    }
}

/// The only thing MugshotHelper does for the engine. The app has its own interface.
@objc(MugshotFailureProtocol) protocol MugshotFailureProtocol {
    /// `scan` and `token` are UUIDs; the token is new for each event and the same when it is sent again.
    func record(_ event: String, scan: String, token: String, withReply reply: @escaping (Bool) -> Void)
}
