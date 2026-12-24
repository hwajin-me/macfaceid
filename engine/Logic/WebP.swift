import Foundation

/// A small lossless WebP (VP8L) writer: macOS reads WebP but cannot write it. One predictor for the
/// whole picture, green subtracted, one set of prefix codes, no back references. Photographs gain
/// little from more. Format: RFC 9649.
enum WebP {
    private struct Bits {
        private(set) var bytes = [UInt8]()
        private var hold: UInt64 = 0, count = 0
        mutating func put(_ value: Int, _ n: Int) {
            guard n > 0 else { return }
            hold |= UInt64(value) << UInt64(count)
            count += n
            while count >= 8 { bytes.append(UInt8(truncatingIfNeeded: hold)); hold >>= 8; count -= 8 }
        }
        mutating func finish() -> [UInt8] {
            if count > 0 { bytes.append(UInt8(truncatingIfNeeded: hold)) }
            (hold, count) = (0, 0)
            return bytes
        }
    }
    /// Canonical prefix codes, bit-reversed as they are written.
    private struct Code {
        var lengths: [Int], codes: [Int]
        /// A single symbol takes no bits at all.
        let single: Bool
        init(_ counts: [Int], limit: Int) {
            let used = counts.indices.filter { counts[$0] > 0 }
            var lengths = [Int](repeating: 0, count: counts.count)
            single = used.count <= 1
            if used.count == 1 {
                lengths[used[0]] = 1
            } else if used.count > 1 {
                var floor = 1
                while true {
                    lengths = Self.tree(counts, used, floor)
                    if lengths.max()! <= limit { break }
                    floor *= 2   // flatter counts, shorter codes
                }
            }
            var next = [Int](repeating: 0, count: limit + 2), per = next
            for l in lengths where l > 0 { per[l] += 1 }
            var code = 0
            for l in 1...limit { code = (code + (l > 1 ? per[l - 1] : 0)) << 1; next[l] = code }
            var codes = [Int](repeating: 0, count: counts.count)
            for i in lengths.indices where lengths[i] > 0 {
                var value = next[lengths[i]], reversed = 0
                next[lengths[i]] += 1
                for _ in 0..<lengths[i] { reversed = reversed << 1 | value & 1; value >>= 1 }
                codes[i] = reversed
            }
            (self.lengths, self.codes) = (lengths, codes)
        }
        private static func tree(_ counts: [Int], _ used: [Int], _ floor: Int) -> [Int] {
            // Two sorted queues: leaves, and the nodes made from them.
            let leaves = used.sorted { (counts[$0], $0) < (counts[$1], $1) }
            var weight = leaves.map { max(counts[$0], floor) }, parent = [Int](repeating: -1, count: leaves.count)
            weight.sort()
            var a = 0, b = leaves.count
            func smallest() -> Int {
                if a < leaves.count, b >= weight.count || weight[a] <= weight[b] { a += 1; return a - 1 }
                b += 1
                return b - 1
            }
            for _ in 1..<leaves.count {
                let x = smallest(), y = smallest()
                weight.append(weight[x] + weight[y]); parent.append(-1)
                (parent[x], parent[y]) = (weight.count - 1, weight.count - 1)
            }
            var depth = [Int](repeating: 0, count: weight.count)
            for i in stride(from: weight.count - 2, through: 0, by: -1) { depth[i] = depth[parent[i]] + 1 }
            var lengths = [Int](repeating: 0, count: counts.count)
            for (i, symbol) in leaves.enumerated() { lengths[symbol] = depth[i] }
            return lengths
        }
        func put(_ symbol: Int, _ bits: inout Bits) { if !single { bits.put(codes[symbol], lengths[symbol]) } }
        /// The code itself, ahead of the data.
        func describe(_ bits: inout Bits) {
            if single {
                let symbol = lengths.firstIndex { $0 > 0 } ?? 0
                precondition(symbol < 256)
                bits.put(1, 1); bits.put(0, 1); bits.put(1, 1); bits.put(symbol, 8)
                return
            }
            var counts = [Int](repeating: 0, count: 19)
            for l in lengths { counts[l] += 1 }
            let inner = Code(counts, limit: 7)
            bits.put(0, 1); bits.put(15, 4)
            for i in [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15] { bits.put(inner.lengths[i], 3) }
            bits.put(0, 1)
            for l in lengths { inner.put(l, &bits) }
        }
    }

    static func encode(_ image: BGRImage) -> Data? {
        let w = image.width, h = image.height
        guard (1...16384).contains(w), (1...16384).contains(h) else { return nil }
        // Residuals of the average of left and above, after subtracting green from red and blue.
        var green = [UInt8](repeating: 0, count: w * h), red = green, blue = green
        image.pixels.withUnsafeBufferPointer { p in
            func pixel(_ i: Int) -> (UInt8, UInt8, UInt8) {
                let g = p[i * 3 + 1]
                return (g, p[i * 3 + 2] &- g, p[i * 3] &- g)
            }
            func mean(_ a: UInt8, _ b: UInt8) -> UInt8 { UInt8((Int(a) + Int(b)) / 2) }
            for y in 0..<h {
                for x in 0..<w {
                    let i = y * w + x, now = pixel(i)
                    let guess: (UInt8, UInt8, UInt8)
                    if x == 0 && y == 0 { guess = (0, 0, 0) }
                    else if y == 0 { guess = pixel(i - 1) }
                    else if x == 0 { guess = pixel(i - w) }
                    else {
                        let l = pixel(i - 1), t = pixel(i - w)
                        guess = (mean(l.0, t.0), mean(l.1, t.1), mean(l.2, t.2))
                    }
                    (green[i], red[i], blue[i]) = (now.0 &- guess.0, now.1 &- guess.1, now.2 &- guess.2)
                }
            }
        }
        func codes(_ g: [UInt8], _ r: [UInt8], _ b: [UInt8]) -> [Code] {
            func count(_ v: [UInt8], _ size: Int) -> [Int] {
                var n = [Int](repeating: 0, count: size)
                for x in v { n[Int(x)] += 1 }
                return n
            }
            return [Code(count(g, 280), limit: 15), Code(count(r, 256), limit: 15), Code(count(b, 256), limit: 15),
                    Code(count([0], 256), limit: 15), Code(count([0], 40), limit: 15)]
        }
        var bits = Bits()
        bits.put(0x2f, 8); bits.put(w - 1, 14); bits.put(h - 1, 14); bits.put(0, 4)
        bits.put(1, 1); bits.put(2, 2)                    // subtract green
        bits.put(1, 1); bits.put(0, 2); bits.put(7, 3)    // predictor, one mode per 512 x 512 block
        let blocks = ((w + 511) / 512) * ((h + 511) / 512), mode = [UInt8](repeating: 7, count: blocks)
        bits.put(0, 1)
        codes(mode, [0], [0]).forEach { $0.describe(&bits) }   // one symbol each: no data follows
        bits.put(0, 1)                                    // no more transforms
        bits.put(0, 2)                                    // no colour cache, one set of codes
        let set = codes(green, red, blue)
        set.forEach { $0.describe(&bits) }
        for i in green.indices {
            set[0].put(Int(green[i]), &bits); set[1].put(Int(red[i]), &bits); set[2].put(Int(blue[i]), &bits)
        }
        var body = bits.finish()
        let size = body.count
        if size % 2 == 1 { body.append(0) }
        func word(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) } }
        return Data(Array("RIFF".utf8) + word(12 + body.count) + Array("WEBPVP8L".utf8) + word(size) + body)
    }
}
