import Darwin
import Foundation

private var enrollmentInterrupted: sig_atomic_t = 0

enum EnrollCommand {
    static func eventData(_ fields: [String: Any]) throws -> Data {
        var d = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        d.append(10)
        return d
    }
    static func preview(_ frame: BGRImage) -> String? {
        let side = min(frame.width, frame.height)
        let square = LogicImage.crop(
            frame, x: (frame.width - side) / 2, y: (frame.height - side) / 2, width: side, height: side)
        return
            (try? LogicImage.jpeg(
                LogicImage.resize(square, width: 360, height: 360, mirror: true), quality: 0.72))?
            .base64EncodedString()
    }
    static func run(_ args: [String]) -> Int32 {
        let json = args.contains("--json")
        let guided = args.contains("--guided")
        let keep = args.contains("--keep-analysis")
        func emit(_ fields: [String: Any]) {
            if json {
                if let data = try? eventData(fields) { FileHandle.standardOutput.write(data) }
            } else {
                switch fields["event"] as? String {
                case "start": print("Enrôlement : \(fields["n"] ?? 0) échantillons à capturer.")
                case "progress": print("  [\(fields["i"] ?? 0)/\(fields["n"] ?? 0)] visage capturé")
                case "done":
                    print(
                        String(
                            format: "\nOK — %@ échantillons gardés (%@ écarté(s)). Cohérence %.3f",
                            String(describing: fields["kept"] ?? 0),
                            String(describing: fields["dropped"] ?? 0), (fields["consistency"] as? Float) ?? 0
                        ))
                case "error":
                    FileHandle.standardError.write(Data("ERREUR : \(fields["msg"] ?? "unknown")\n".utf8))
                default: break
                }
            }
        }
        let engine: FaceEngine
        let camera: Camera
        do { engine = try FaceEngine(modelsDirectory: Config.modelsDirectory) } catch {
            emit(["event": "error", "msg": "models-missing", "detail": String(describing: error)])
            return 1
        }
        do { camera = try Camera() } catch {
            emit(["event": "error", "msg": "camera-unavailable"])
            return 1
        }
        enrollmentInterrupted = 0
        let oldInt = signal(SIGINT) { _ in enrollmentInterrupted = 1 }
        let oldTerm = signal(SIGTERM) { _ in enrollmentInterrupted = 1 }
        defer {
            signal(SIGINT, oldInt)
            signal(SIGTERM, oldTerm)
        }
        camera.start()
        defer { camera.stop() }
        camera.warmUp(fixed: true)  // enrollment always discards the full warm-up, like the reference
        let desired = max(1, Config.enrollSamples)
        let perSector = max(1, Int(ceil(Double(desired) / 16)))
        let coverage = HeadCoverage(perSector)
        let total = guided ? 2 * (1 + 8 * perSector) : desired
        var samples = [[Float]]()
        var images = [[String: Any]]()
        var pass = 1
        var waiting = false
        var started = ProcessInfo.processInfo.systemUptime
        var lastCapture = guided ? started : 0  // non-guided captures the first valid frame at once
        var lastFrame = started
        var lastDelivery = started  // any frame from the camera; none for 5 s means it is busy or gone
        var pending = Data()
        emit(guided ? ["event": "start", "n": total, "passes": 2] : ["event": "start", "n": total])
        while samples.count < total {
            if enrollmentInterrupted != 0 {
                emit(["event": "error", "msg": "interrupted"])
                return 1
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - started > (waiting ? 180 : Config.enrollTimeoutS) {
                emit([
                    "event": "error", "msg": "enroll-timeout",
                ])
                return 1
            }
            if guided && waiting {
                var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                if poll(&fd, 1, 0) > 0 {
                    var bytes = [UInt8](repeating: 0, count: 1024)
                    let n = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
                    if n <= 0 { return 1 }
                    pending.append(contentsOf: bytes.prefix(n))
                    while let newline = pending.firstIndex(of: 10) {
                        let line = String(data: pending.prefix(upTo: newline), encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        pending.removeSubrange(...newline)
                        if line == "CONTINUE" {
                            waiting = false
                            pass = 2
                            coverage.resetPass()
                            started = now
                            emit(["event": "pass-start", "passIndex": pass, "coverage": coverage.coverage])
                        }
                    }
                    if pending.count > 4096 { return 1 }
                }
            }
            guard let frame = camera.read(timeout: 0.5) else {
                if ProcessInfo.processInfo.systemUptime - lastDelivery > 5 {
                    emit(["event": "error", "msg": "camera-unavailable"])
                    return 1
                }
                continue
            }
            lastDelivery = now
            if !guided {
                if now - lastCapture > 0.4, let result = engine.frameFeature(frame) {
                    samples.append(result.feature)
                    lastCapture = now
                    emit(["event": "progress", "i": samples.count, "n": total])
                }
                continue
            }
            if now - lastFrame < 0.09 { continue }
            lastFrame = now
            let faces = engine.detect(frame)
            var hint = faces.isEmpty ? "no-face" : "one-face"
            var pose: (Double, Double)?
            if faces.count == 1 {
                let face = faces[0]
                hint = Enrollment.facePosition(face, width: frame.width, height: frame.height)
                if hint == "move" {
                    pose = Enrollment.landmarkPose(face)
                    if pose == nil { hint = "center" }
                }
                if let p = pose, !waiting {
                    if !coverage.centered { hint = "look-straight" }
                    if now - lastCapture >= 0.28 && coverage.needsSample(p) {
                        let feature = engine.feature(frame, face: face)
                        if feature.count == 128 {
                            var image: [String: Any] = [:]
                            if keep {
                                do { image = try Library.capture(engine, frame, face) } catch {
                                    emit(["event": "error", "msg": "analysis-failed"])
                                    return 1
                                }
                            }
                            if coverage.capture(p) {
                                samples.append(feature)
                                if keep {
                                    image["sector"] = coverage.direction(p).sector ?? 8
                                    // Sample the scene without retaining an uncropped frame.
                                    var totalLight = 0, count = 0
                                    for y in stride(from: 0, to: frame.height, by: 16) {
                                        for x in stride(from: 0, to: frame.width, by: 16) {
                                            let i = (y * frame.width + x) * 3
                                            totalLight += (Int(frame.pixels[i]) + 2 * Int(frame.pixels[i+1]) + Int(frame.pixels[i+2])) / 4
                                            count += 1
                                        }
                                    }
                                    image["sceneLight"] = totalLight / max(1, count)
                                    images.append(image)
                                }
                                lastCapture = now
                                emit([
                                    "event": "progress", "i": samples.count, "n": total, "passIndex": pass,
                                    "coverage": coverage.coverage,
                                ])
                            }
                        }
                    }
                }
            }
            let direction = pose.map { coverage.direction($0) }
            emit([
                "event": "frame", "jpeg": preview(frame) as Any? ?? NSNull(), "hint": hint, "passIndex": pass,
                "coverage": coverage.coverage, "sector": direction?.sector as Any? ?? NSNull(),
                "headX": direction?.x ?? 0, "headY": direction?.y ?? 0,
            ])
            if coverage.complete && !waiting {
                if pass == 2 { break }
                waiting = true
                started = now
                emit(["event": "pass-complete", "passIndex": pass])
            }
        }
        guard samples.count >= desired else {
            emit(["event": "error", "msg": "not-enough-samples"])
            return 1
        }
        let filtered = Enrollment.filterOutliers(samples)
        var mean = [Float](repeating: 0, count: 128)
        for row in filtered.rows { for k in mean.indices { mean[k] += row[k] } }
        for k in mean.indices { mean[k] /= Float(filtered.rows.count) }
        let consistency =
            filtered.rows.reduce(Float(0)) { $0 + Cosine.similarity(mean, $1) } / Float(filtered.rows.count)
        do {
            let selected = images.isEmpty ? [] : filtered.indices.map { images[$0] }
            let kept = try Library.enroll(filtered.rows, images: selected, append: args.contains("--append"))
            emit([
                "event": "done", "kept": kept, "dropped": samples.count - filtered.rows.count,
                "consistency": consistency,
            ])
            return 0
        } catch {
            emit(["event": "error", "msg": "save-failed", "detail": String(describing: error)])
            return 1
        }
    }
}
