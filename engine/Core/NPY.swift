import Foundation

enum CoreError: Error { case invalid(String) }
enum NPY {
    static func read(_ data: Data) throws -> [[Float]] {
        let b = [UInt8](data)
        guard b.count >= 10, Array(b[0..<6]) == [147, 78, 85, 77, 80, 89], b[7] == 0, b[6] == 1 || b[6] == 2
        else { throw CoreError.invalid("npy magic/version") }
        let start = b[6] == 1 ? 10 : 12
        guard b.count >= start else { throw CoreError.invalid("header") }
        let len = (8..<start).reduce(0) { $0 | (Int(b[$1]) << (8 * ($1 - 8))) }
        guard len <= b.count - start, let header = String(bytes: b[start..<start + len], encoding: .ascii)
        else { throw CoreError.invalid("header") }
        func capture(_ pattern: String) -> [String]? {
            guard let r = try? NSRegularExpression(pattern: pattern),
                let m = r.firstMatch(in: header, range: NSRange(header.startIndex..., in: header))
            else { return nil }
            return (1..<m.numberOfRanges).map { (header as NSString).substring(with: m.range(at: $0)) }
        }
        guard capture("['\"]descr['\"]\\s*:\\s*['\"](<f4)['\"]") != nil,
            capture("['\"]fortran_order['\"]\\s*:\\s*(False)") != nil,
            let shape = capture("['\"]shape['\"]\\s*:\\s*\\(\\s*([0-9]+)\\s*,\\s*([0-9]+)\\s*,?\\s*\\)"),
            let n = Int(shape[0]), let d = Int(shape[1]), d > 0,
            n <= (b.count - start - len) / 4 / d,
            n * d * 4 == b.count - start - len
        else { throw CoreError.invalid("npy dtype/order/shape") }
        var result = [[Float]]()
        for row in 0..<n {
            result.append(
                (0..<d).map { col in
                    let i = start + len + (row * d + col) * 4
                    let bits =
                        UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
                    return Float(bitPattern: bits)
                })
        }
        return result
    }
    static func write(_ rows: [[Float]]) -> Data {
        let d = rows.first?.count ?? 128
        precondition(rows.allSatisfy { $0.count == d })
        var header = "{'descr': '<f4', 'fortran_order': False, 'shape': (\(rows.count), \(d)), }"
        header += String(repeating: " ", count: 64 - ((10 + header.utf8.count + 1) % 64)) + "\n"
        var data = Data([
            147, 78, 85, 77, 80, 89, 1, 0, UInt8(header.utf8.count & 255), UInt8(header.utf8.count >> 8),
        ])
        data.append(contentsOf: header.utf8)
        for row in rows {
            for f in row {
                var bits = f.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            }
        }
        return data
    }
}
