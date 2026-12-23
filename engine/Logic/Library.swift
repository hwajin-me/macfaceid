import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Vision

enum Library {
    static func key(_ vector: [Float]) -> String { LogicStorage.hash(LogicStorage.vectorBytes([vector])) }
    static func read() throws -> [[String: Any]] {
        let path = LogicStorage.path("embeddings.npy")
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        let rows = try NPY.read(Data(contentsOf: path))
        let metaURL = LogicStorage.path("samples.json")
        // Only descriptions and images: damaged or missing, the enrolled vectors still count.
        let meta = (try? Data(contentsOf: metaURL)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]]
        } ?? []
        return rows.enumerated().map { i, v in
            var row: [String: Any] =
                i < meta.count && meta[i]["hash"] as? String == key(v)
                ? meta[i] : ["group": "Legacy", "id": "\(key(v))-\(i)"]
            row["vector"] = v
            return row
        }
    }
    static func write(_ rows: [[String: Any]]) throws {
        var vectors = [[Float]]()
        var meta = [[String: Any]]()
        var ids = Set<String>()
        for row in rows {
            guard let id = row["id"] as? String, ids.insert(id).inserted,
                let nums = row["vector"] as? [NSNumber]
            else { throw CocoaError(.coderInvalidValue) }
            let v = nums.map(\.floatValue)
            guard v.count == 128, v.allSatisfy(\.isFinite), v.contains(where: { $0 != 0 }) else {
                throw CocoaError(.coderInvalidValue)
            }
            vectors.append(v)
            var m = row
            m.removeValue(forKey: "vector")
            m["hash"] = key(v)
            meta.append(m)
        }
        let data = try JSONSerialization.data(withJSONObject: meta)
        try Robustness.reset()
        if vectors.isEmpty {
            if FileManager.default.fileExists(atPath: LogicStorage.path("embeddings.npy").path) {
                try FileManager.default.removeItem(at: LogicStorage.path("embeddings.npy"))
            }
        } else {
            try LogicStorage.atomic(NPY.write(vectors), to: LogicStorage.path("embeddings.npy"))
        }
        try LogicStorage.atomic(data, to: LogicStorage.path("samples.json"))
    }
    static func enroll(_ vectors: [[Float]], images: [[String: Any]], append: Bool) throws -> Int {
        let group = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var images = images
        try addMotion(&images)
        return try LogicStorage.locked("library.lock") {
            var rows = append ? try read() : []
            for (i, v) in vectors.enumerated() {
                var row = i < images.count ? images[i] : [:]
                row["group"] = group
                row["id"] = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                row["vector"] = v
                rows.append(row)
            }
            try write(rows)
            return rows.count
        }
    }
    // Python json.dumps(sort_keys=True) includes spaces and ASCII escapes.
    static func canonicalJSON(_ object: Any) throws -> String {
        if let dict = object as? [String: Any] {
            return "{"
                + (try dict.keys.sorted().map { try canonicalJSON($0) + ": " + canonicalJSON(dict[$0]!) })
                .joined(
                    separator: ", ") + "}"
        }
        if let array = object as? [Any] {
            return "[" + (try array.map(canonicalJSON)).joined(separator: ", ") + "]"
        }
        if let s = object as? String {
            var result = "\""
            for u in s.utf16 {
                switch u {
                case 34: result += "\\\""
                case 92: result += "\\\\"
                case 8: result += "\\b"
                case 9: result += "\\t"
                case 10: result += "\\n"
                case 12: result += "\\f"
                case 13: result += "\\r"
                case 0..<32, 127...65535: result += String(format: "\\u%04x", u)
                default: result += String(UnicodeScalar(u)!)
                }
            }
            return result + "\""
        }
        if object is NSNull { return "null" }
        guard let n = object as? NSNumber else { throw CocoaError(.coderInvalidValue) }
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
        guard n.doubleValue.isFinite else { throw CocoaError(.coderInvalidValue) }
        // Float32 vectors must be expanded to their exact Double value, like ndarray.tolist().
        if ["f", "d"].contains(String(cString: n.objCType)) {
            return canonicalFloat(n.doubleValue)
        }
        return n.stringValue
    }
    static func canonicalFloat(_ value: Double) -> String {
        let raw = String(value)
        guard let e = raw.firstIndex(of: "e"), let exponent = Int(raw[raw.index(after: e)...]) else {
            return raw
        }
        var mantissa = String(raw[..<e])
        if exponent >= -4 && exponent < 16 {
            let negative = mantissa.hasPrefix("-")
            if negative { mantissa.removeFirst() }
            let digits = mantissa.replacingOccurrences(of: ".", with: "")
            let point = 1 + exponent
            let expanded: String
            if point <= 0 {
                expanded = "0." + String(repeating: "0", count: -point) + digits
            } else if point >= digits.count {
                expanded = digits + String(repeating: "0", count: point - digits.count) + ".0"
            } else {
                let split = digits.index(digits.startIndex, offsetBy: point)
                expanded = String(digits[..<split]) + "." + String(digits[split...])
            }
            return (negative ? "-" : "") + expanded
        }
        if mantissa.hasSuffix(".0") { mantissa.removeLast(2) }
        return mantissa + "e" + (exponent < 0 ? "-" : "+") + String(format: "%02d", abs(exponent))
    }
    static func revision(_ rows: [[String: Any]]) throws -> String {
        LogicStorage.hash(Data(try canonicalJSON(rows).utf8))
    }
    static func jpeg(_ image: BGRImage) throws -> String { try LogicImage.jpeg(image).base64EncodedString() }
    static func capture(_ engine: FaceEngine, _ frame: BGRImage, _ face: FaceRow) throws -> [String: Any] {
        let aligned = engine.align(frame, face: face)
        let gray = grayscale(aligned)
        return [
            "face": try jpeg(LogicImage.resize(Attention.crop(frame, face), width: 180, height: 180)),
            "aligned": try jpeg(aligned),
            "eyes": try jpeg(LogicImage.crop(aligned, x: 16, y: 36, width: 80, height: 30)),
            "light": Int(gray.reduce(0) { $0 + Int($1) } / max(1, gray.count)),
            "lighting": try jpeg(colorize(gray, width: aligned.width, height: aligned.height, inferno: true)),
        ]
    }
    static func grayscale(_ img: BGRImage) -> [UInt8] {
        stride(from: 0, to: img.pixels.count, by: 3).map { (i: Int) -> UInt8 in
            let blue: Int = Int(img.pixels[i]) * 1868
            let green: Int = Int(img.pixels[i + 1]) * 9617
            let red: Int = Int(img.pixels[i + 2]) * 4899
            return UInt8((blue + green + red + 8192) >> 14)
        }
    }
    static func decode(_ value: Any?) throws -> BGRImage {
        guard let s = value as? String, let data = Data(base64Encoded: s),
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width <= 2048,
            image.height <= 2048
        else { throw CocoaError(.fileReadCorruptFile) }
        let w = image.width
        let h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard
                let c = CGContext(
                    data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw CocoaError(.fileReadCorruptFile) }
        var pixels = [UInt8]()
        for i in stride(from: 0, to: rgba.count, by: 4) { pixels += [rgba[i + 2], rgba[i + 1], rgba[i]] }
        return BGRImage(width: w, height: h, pixels: pixels)
    }
    // Dense local block matching substitutes for Farneback. Visualization only: no depth claim.
    static func addMotion(_ entries: inout [[String: Any]]) throws {
        guard entries.count > 1 else { return }
        let reference = try decode(entries[0]["aligned"])
        let a = grayscale(reference)
        func buffer(_ image: BGRImage) throws -> CVPixelBuffer {
            var result: CVPixelBuffer?
            guard
                CVPixelBufferCreate(
                    kCFAllocatorDefault, image.width, image.height,
                    kCVPixelFormatType_32BGRA, nil, &result) == kCVReturnSuccess, let result
            else {
                throw CocoaError(.coderInvalidValue)
            }
            guard CVPixelBufferLockBaseAddress(result, []) == kCVReturnSuccess else {
                throw CocoaError(.coderInvalidValue)
            }
            defer { CVPixelBufferUnlockBaseAddress(result, []) }
            guard let raw = CVPixelBufferGetBaseAddress(result) else { throw CocoaError(.coderInvalidValue) }
            let base = raw.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(result)
            let gray = grayscale(image)
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let offset = y * stride + x * 4
                    for c in 0..<3 { base[offset + c] = gray[y * image.width + x] }
                    base[offset + 3] = 255
                }
            }
            return result
        }
        var referenceBuffer: CVPixelBuffer?
        for i in 1..<entries.count {
            let img = try decode(entries[i]["aligned"])
            let b = grayscale(img)
            let w = img.width
            let h = img.height
            guard w == reference.width, h == reference.height else { throw CocoaError(.fileReadCorruptFile) }
            var magnitude = [UInt8](repeating: 0, count: w * h)
            // Constant fields have no identifiable displacement; reject aperture noise.
            if a.min() != a.max() && b.min() != b.max() && a != b {
                let refBuf: CVPixelBuffer
                if let cached = referenceBuffer {
                    refBuf = cached
                } else {
                    refBuf = try buffer(reference)
                    referenceBuffer = refBuf
                }
                let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: try buffer(img))
                request.computationAccuracy = .high
                request.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
                try VNImageRequestHandler(cvPixelBuffer: refBuf).perform([request])
                guard let flow = request.results?.first?.pixelBuffer,
                    CVPixelBufferGetWidth(flow) == w, CVPixelBufferGetHeight(flow) == h,
                    CVPixelBufferLockBaseAddress(flow, .readOnly) == kCVReturnSuccess
                else {
                    throw CocoaError(.coderInvalidValue)
                }
                defer { CVPixelBufferUnlockBaseAddress(flow, .readOnly) }
                let stride = CVPixelBufferGetBytesPerRow(flow) / MemoryLayout<Float>.size
                guard stride >= w * 2, let raw = CVPixelBufferGetBaseAddress(flow) else {
                    throw CocoaError(.coderInvalidValue)
                }
                let base = raw.assumingMemoryBound(to: Float.self)
                for y in 0..<h {
                    for x in 0..<w {
                        let dx = base[y * stride + x * 2]
                        let dy = base[y * stride + x * 2 + 1]
                        let value = hypot(dx, dy) * 24
                        magnitude[y * w + x] = value.isFinite ? UInt8(min(255, max(0, value))) : 0
                    }
                }
            }
            entries[i]["motion"] = try jpeg(colorize(magnitude, width: w, height: h, inferno: false))
        }
    }
    static func colorize(_ gray: [UInt8], width: Int, height: Int, inferno: Bool) -> BGRImage {
        let table = inferno ? LogicColorTables.inferno : LogicColorTables.viridis
        return BGRImage(
            width: width, height: height,
            pixels: gray.flatMap { v in
                let i = Int(v) * 3
                return Array(table[i..<i + 3])
            })
    }
}
enum LibraryCommand {
    static func run(_ args: [String]) -> Int32 {
        guard args.isEmpty || args == ["replace"] else { return 2 }
        do {
            return try LogicStorage.locked("library.lock") {
                var rows = try Library.read()
                if args == ["replace"] {
                    guard
                        let request = try JSONSerialization.jsonObject(
                            with: FileHandle.standardInput.readDataToEndOfFile()) as? [String: Any],
                        let rev = request["revision"] as? String,
                        let samples = request["samples"] as? [[String: Any]]
                    else { return 2 }
                    guard rev == (try Library.revision(rows)) else { return 3 }
                    try Library.write(samples)
                    rows = try Library.read()
                }
                let data = try JSONSerialization.data(
                    withJSONObject: ["revision": try Library.revision(rows), "samples": rows],
                    options: [.sortedKeys])
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data([10]))
                return 0
            }
        } catch { return 1 }
    }
}
