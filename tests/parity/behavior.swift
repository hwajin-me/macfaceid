import Darwin
import Foundation

private final class Capture: DaemonCapture {
    var closed = false
    var inferred = 0
    var warmed = 0
    func next() throws -> DaemonObservation? {
        inferred += 1
        return DaemonObservation(score: 1, brightness: 100)
    }
    func next(warmingUp: Bool) throws -> DaemonObservation? {
        if warmingUp {
            warmed += 1
            return DaemonObservation(score: -1, brightness: 100)
        }
        return try next()
    }
    func close() { closed = true }
}
@main struct BehaviorParity {
    static func main() throws {
        precondition(VerifyClient.timeout([]) == 115)
        precondition(VerifyClient.timeout(["--lock"]) == (VerifyClient.sealRequiresPeer() ? 45 : 7))
        precondition(VerifyClient.transportError("fixture") == 2)
        var warmup = CaptureWarmup(limit: 3, delta: 1)
        precondition(!warmup.consume(10))
        precondition(!warmup.consume(20))
        precondition(warmup.consume(30))
        var stable = CaptureWarmup(limit: 10, delta: 2)
        precondition(!stable.consume(10))
        precondition(stable.consume(11))
        let json = try Library.canonicalJSON(["a": 1.0, "b": 1e-5, "c": 1e20])
        precondition(
            json
                == "{\"a\": 1.0, \"b\": 1e-05, \"c\": 1e+20}")
        let rows: [[Float]] = [[1e8, 1], [-1e8, 2], [3, 4], [5, 6]]
        let filtered = Enrollment.filterOutliers(rows)
        for i in rows.indices {
            var mean: [Float] = [0, 0]
            for j in rows.indices where i != j { for k in mean.indices { mean[k] += rows[j][k] } }
            for k in mean.indices { mean[k] /= 3 }
            precondition(filtered.scores[i] == Cosine.similarity(rows[i], mean))
        }
        let capture = Capture()
        var chooser = 0
        let deps = DaemonDependencies(
            protectedInstall: { true }, snapshot: { DaemonPolicy(enrolled: [[1]], liveness: false) },
            userPolicy: { DaemonPolicy(enrolled: [[1]], liveness: false) }, capture: { _, _ in capture },
            turn: { _, _ in 1 },
            helper: { _, _, _, _ in
                chooser += 1
                return Helpers.Result(status: 0, output: "face")
            }, peer: { _, _, _ in true }, helperDirectory: URL(fileURLWithPath: "/nonexistent"),
            hud: { _, _, _ in nil })
        let daemon = Daemon(dependencies: deps)
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--duplicate" {
            exit(
                DaemonServer(daemon: daemon).serve(directory: URL(fileURLWithPath: CommandLine.arguments[2])))
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lockFD = open(directory.appendingPathComponent("daemon.lock").path, O_CREAT | O_RDWR, 0o600)
        precondition(lockFD >= 0 && flock(lockFD, LOCK_EX | LOCK_NB) == 0)
        defer { close(lockFD) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--duplicate", directory.path]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0)

        precondition(daemon.handle("VERIFY", euid: 0) == "OK")
        precondition(chooser == 0)  // Face ID replaces the password step: never a chooser
        precondition(capture.closed && capture.warmed == 2 && capture.inferred == 2)
        chooser = 0
        precondition(daemon.handle("VERIFY_AUTHZ", euid: 0) == "OK" && chooser == 0)
        print("behavior parity OK")
    }
}
