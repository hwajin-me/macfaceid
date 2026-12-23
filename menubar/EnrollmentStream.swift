import Foundation

/// Pipe reads can split a JPEG/JSON event anywhere, including inside UTF-8.
final class EnrollmentStream {
    private var pending = Data()
    private var droppingOversizeLine = false
    private let limit = 2_000_000
    private let lock = NSLock()

    func consume(_ data: Data) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        var events = [[String: Any]]()
        // Only search new bytes. A fragmented frame must not rescan its entire prefix.
        var start = data.startIndex
        while start < data.endIndex {
            let newline = data[start...].firstIndex(of: 0x0A)
            let end = newline ?? data.endIndex
            if !droppingOversizeLine {
                if end - start > limit - pending.count {
                    pending = Data()
                    droppingOversizeLine = true
                } else {
                    pending.append(data[start..<end])
                }
            }
            guard let newline else { break }
            if !droppingOversizeLine, !pending.isEmpty,
               let event = (try? JSONSerialization.jsonObject(with: pending)) as? [String: Any] {
                events.append(event)
            }
            pending.removeAll(keepingCapacity: true)
            droppingOversizeLine = false
            start = data.index(after: newline)
        }
        return events
    }
}
