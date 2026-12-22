import Foundation

enum DiagCommand {
    static func run(_ args: [String]) -> Int32 {
        let duration = args.first.flatMap(Double.init) ?? 6
        guard duration.isFinite, duration > 0 else { return 2 }
        do {
            guard let data = try? Data(contentsOf: Config.embeddingsPath),
                let rows = try? NPY.read(data), !rows.isEmpty, rows.allSatisfy({ $0.count == 128 })
            else {
                fputs("Aucun embedding enrôlé. Lance d'abord : faceid enroll\n", stderr)
                return 1
            }
            var mean = [Float](repeating: 0, count: 128)
            for row in rows { for i in mean.indices { mean[i] += row[i] } }
            for i in mean.indices { mean[i] /= Float(rows.count) }
            let consistency = rows.map { Cosine.similarity(mean, $0) }
            var worst: Float = 1
            for i in rows.indices {
                for j in rows.indices where j > i { worst = min(worst, Cosine.similarity(rows[i], rows[j])) }
            }
            print("=== Santé de l'enrôlement ===")
            print("  \(rows.count) vecteurs enrôlés")
            print(
                String(
                    format: "  cohérence (cos vs moyenne) : moy=%.3f  min=%.3f  max=%.3f",
                    consistency.reduce(0, +) / Float(rows.count), consistency.min()!, consistency.max()!))
            print(
                String(format: "  paire la moins cohérente   : %.3f (si très bas → enrôlement bruité)", worst)
            )
            print(String(format: "\n=== Capture live %.0fs (regarde la caméra) ===", duration))
            let engine = try FaceEngine(modelsDirectory: Config.modelsDirectory)
            let camera: Camera
            do { camera = try Camera() } catch {
                fputs("ERREUR : caméra non autorisée/indisponible dans CE contexte.\n", stderr)
                return 2
            }
            camera.start()
            defer { camera.stop() }
            let start = ProcessInfo.processInfo.systemUptime
            var frames = 0
            var scores = [Float]()
            while ProcessInfo.processInfo.systemUptime - start < duration {
                guard let img = camera.read(timeout: 0.5) else { continue }
                frames += 1
                guard let face = FaceEngine.largestFace(engine.detect(img)) else { continue }
                if min(face.values[2], face.values[3]) < Config.minFaceSize {
                    print(
                        String(
                            format: "  frame %3d : visage trop petit (%dx%d px)",
                            frames, Int(face.values[2]), Int(face.values[3])))
                    continue
                }
                let result = (feature: engine.feature(img, face: face), face: face)
                let score = Cosine.best(result.feature, rows)
                scores.append(score)
                print(
                    String(
                        format: "  frame %3d : [%@] score=%.3f visage %dx%d px", frames,
                        score >= Config.cosineThreshold ? "OK  " : "fail", score,
                        Int(result.face.values[2]), Int(result.face.values[3])))
            }
            print("\n=== Résumé ===")
            print("  frames lues            : \(frames)")
            print("  frames avec visage     : \(scores.count)")
            if let maximum = scores.max(), let minimum = scores.min() {
                print(
                    String(
                        format: "  score  max=%.3f  moy=%.3f  min=%.3f", maximum,
                        scores.reduce(0, +) / Float(scores.count), minimum))
                print("  seuil actuel           : \(Config.cosineThreshold)")
                print(
                    "  frames au-dessus seuil : \(scores.filter { $0 >= Config.cosineThreshold }.count)/\(scores.count)"
                )
                print("\nInterprétation :")
                if maximum >= 0.45 {
                    print("  → scores bons : le pipeline marche. Si le daemon échoue,")
                    print("    c'est l'autorisation caméra sous launchd (TCC).")
                } else if maximum >= 0.30 {
                    print("  → scores moyens : baisse FACEID_THRESHOLD (~0.30) ou")
                    print("    ré-enrôle dans les mêmes conditions de lumière.")
                } else {
                    print("  → scores bas : ré-enrôlement nécessaire (enrôlement bruité")
                    print("    ou conditions très différentes).")
                }
            } else {
                print("  aucun visage exploitable capté (cadre/lumière ?).")
            }
            return 0
        } catch {
            print(error)
            return 1
        }
    }
}
enum BenchmarkCommand {
    static func run(_ args: [String]) -> Int32 {
        var runs = 60
        var pairs = 0
        var folders = [URL]()
        var index = 0
        var threads = [Int]()
        while index < args.count {
            let arg = args[index]
            if arg == "--runs" || arg == "--startup-pairs" {
                index += 1
                guard index < args.count, let n = Int(args[index]), n >= (arg == "--runs" ? 1 : 0) else {
                    return 2
                }
                if arg == "--runs" { runs = n } else { pairs = n }
            } else if arg == "--threads" {
                while index + 1 < args.count, let n = Int(args[index + 1]), n > 0 {
                    threads.append(n)
                    index += 1
                }
                if threads.isEmpty { return 2 }
            } else if arg.hasPrefix("--") {
                return 2
            } else {
                folders.append(URL(fileURLWithPath: arg))
            }
            index += 1
        }
        if folders.isEmpty { folders = [Config.modelsDirectory] }
        // Deterministic native PRNG: synthetic inference input only.
        var state: UInt64 = 18
        func randomImage(_ w: Int, _ h: Int) -> BGRImage {
            let pixels = (0..<(w * h * 3)).map { _ -> UInt8 in
                state = state &* 6_364_136_223_846_793_005 &+ 1
                return UInt8(truncatingIfNeeded: state >> 32)
            }
            return BGRImage(width: w, height: h, pixels: pixels)
        }
        let img = randomImage(640, 480)
        let crop = randomImage(112, 112)
        let cropFace = FaceRow(values: [
            0, 0, 112, 112, 38.2946, 51.6963, 73.5318, 51.5014, 56.0252, 71.7366, 41.5493, 92.3655, 70.7299,
            92.2041, 1,
        ])
        func summary(_ samples: [Double]) -> String {
            let a = samples.sorted()
            func percentile(_ p: Double) -> Double {
                let x = Double(a.count - 1) * p
                let i = Int(x)
                let j = min(a.count - 1, i + 1)
                return a[i] + (a[j] - a[i]) * (x - Double(i))
            }
            return "medianMs=\(percentile(0.5)) p95Ms=\(percentile(0.95))"
        }
        func measure(_ body: () throws -> Void) throws -> String {
            var values = [Double]()
            for _ in 0...runs {
                let t = ProcessInfo.processInfo.systemUptime
                try body()
                values.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
            }
            return "firstMs=\(values[0]) " + summary(Array(values.dropFirst()))
        }
        do {
            if pairs > 0 {
                var timings = [[Double](), [Double]()]
                var reference: [Float]?
                var referenceDetections: [[Float]]?
                for run in 0..<pairs {
                    for warm in [run % 2, 1 - run % 2] {
                        let engine = try FaceEngine(modelsDirectory: folders[0])
                        if warm == 1 { try engine.warmUp() }
                        let t = ProcessInfo.processInfo.systemUptime
                        let detections = engine.detect(img).map(\.values)
                        if let expected = referenceDetections {
                            guard detections == expected else { return 1 }
                        } else {
                            referenceDetections = detections
                        }
                        let vector = engine.feature(crop, face: cropFace)
                        guard vector.count == 128 else { return 1 }
                        timings[warm].append((ProcessInfo.processInfo.systemUptime - t) * 1000)
                        if let r = reference {
                            guard r.count == vector.count,
                                zip(r, vector).allSatisfy({ abs($0 - $1) <= 1e-6 + abs($0) * 1e-6 })
                            else { return 1 }
                        } else {
                            reference = vector
                        }
                    }
                }
                print("cold " + summary(timings[0]))
                print("warmed " + summary(timings[1]))
            }
            if !threads.isEmpty {
                print(
                    "CoreML manages inference threads; requested OpenCV thread counts do not apply: \(threads)"
                )
            }
            for folder in folders {
                let engine = try FaceEngine(modelsDirectory: folder)
                print("\(folder.path) synthetic input")
                print("YuNet " + (try measure { _ = engine.detect(img) }))
                print(
                    "SFace+align "
                        + (try measure {
                            guard engine.feature(crop, face: cropFace).count == 128 else {
                                throw CocoaError(.coderInvalidValue)
                            }
                        }))
            }
            return 0
        } catch {
            print(error)
            return 1
        }
    }
}
