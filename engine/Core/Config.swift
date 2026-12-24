import Foundation

enum Config {
    static let paths = Paths()
    static let helpersDirectory = paths.helpersDirectory
    static let modelsDirectory = paths.modelsDirectory
    static let appDirectory = paths.appDirectory
    static let embeddingsPath = paths.embeddings
    static let socketPath = paths.socket
    static let i18nPath = paths.i18nDirectory.appendingPathComponent("engine.json")
    static func number(_ key: String, _ fallback: Double) -> Double {
        guard let x = Double(ProcessInfo.processInfo.environment[key] ?? ""), x.isFinite else {
            return fallback
        }
        return x
    }
    static func flag(_ key: String, _ fallback: Bool) -> Bool {
        let s = ProcessInfo.processInfo.environment[key] ?? ""
        return s.isEmpty ? fallback : s != "0"
    }
    static let parallaxEnabled = flag("FACEID_PARALLAX", false)
    static let historyEnabled = flag("FACEID_HISTORY", true)
    static let historyDays = [1, 7, 30, 60, 90].first { $0 == Int(number("FACEID_HISTORY_DAYS", 30)) } ?? 30
    /// A picture of every authentication that succeeds: only with the history, and only when asked for.
    static let photosEnabled = historyEnabled && flag("FACEID_PHOTOS", false)
    static let photoFormat = ProcessInfo.processInfo.environment["FACEID_PHOTO_FORMAT"] ?? "heic"
    static let hudEnabled = flag("FACEID_HUD", true)
    static let defaultCosineThreshold: Float = 0.36
    static let cosineThreshold = Float(number("FACEID_THRESHOLD", Double(defaultCosineThreshold)))
    static let cameraWarmupFrames = Int(number("FACEID_WARMUP", 8))
    static let warmupStableDelta = number("FACEID_WARMUP_DELTA", 1.5)
    static let detectConfidence = Float(number("FACEID_DETECT_CONF", 0.7))
    static let enrollSamples = Int(number("FACEID_ENROLL_SAMPLES", 12))
    static let enrollTimeoutS = number("FACEID_ENROLL_TIMEOUT", 60)
    static let verifyRequiredMatches = max(2, Int(number("FACEID_REQUIRED_MATCHES", 2)))
    static let verifyMaxFrames = Int(number("FACEID_MAX_FRAMES", 300))
    static let verifyTimeoutS = number("FACEID_TIMEOUT", 8)
    static let verifyNoFaceAbortS = min(8, max(2.5, number("FACEID_NO_FACE_ABORT", 5)))
    // Leave time for the 7-second lock client to receive the reply.
    static let lockTimeoutS = min(6, max(4.5, number("FACEID_LOCK_TIMEOUT", 6)))
    static let minFaceSize = Float(number("FACEID_MIN_FACE", 80))
    static let adaptiveEnabled = (ProcessInfo.processInfo.environment["FACEID_ADAPTIVE"] ?? "1") == "1"
    static let adaptiveMargin = max(0, number("FACEID_ADAPTIVE_MARGIN", 0.12))
    static var cameraIndex: Int? { ProcessInfo.processInfo.environment["FACEID_CAMERA"].flatMap(Int.init) }
    static func t(_ key: String, fallback: String = "") -> String { I18n.shared.t(key, fallback: fallback) }
}
