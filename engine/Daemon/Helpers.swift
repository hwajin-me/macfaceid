import Darwin
import Foundation

final class RequestBudget {
    private(set) var deadline: TimeInterval
    let disconnected: () -> Bool
    init(seconds: Double, disconnected: @escaping () -> Bool = { false }) {
        deadline = ProcessInfo.processInfo.systemUptime + seconds
        self.disconnected = disconnected
    }
    var remaining: Double { max(0, deadline - ProcessInfo.processInfo.systemUptime) }
    private var dismissed: () -> Bool = { false }
    var cancelled: Bool { remaining <= 0 || disconnected() || dismissed() }
    /// Another way for the person to end the request, for the step that starts now.
    func alsoCancelled(when dismissed: @escaping () -> Bool) { self.dismissed = dismissed }
    /// Grants more time for a step that waits on a person (peer approval), never less.
    func extend(atLeast seconds: Double) {
        deadline = max(deadline, ProcessInfo.processInfo.systemUptime + seconds)
    }
}

enum Helpers {
    struct Result {
        let status: Int32
        let output: String
    }
    static func run(_ path: String, _ arguments: [String], timeout: Double, budget: RequestBudget) -> Result?
    {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let lock = NSLock()
        var bytes = Data()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            // End of file: the handler would be called again and again until removed.
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            lock.lock()
            if bytes.count < 65536 { bytes.append(chunk.prefix(65536 - bytes.count)) }
            lock.unlock()
        }
        do { try process.run() } catch {
            output.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        let end = ProcessInfo.processInfo.systemUptime + min(timeout, budget.remaining)
        var aborted = false
        while process.isRunning {
            if budget.cancelled || ProcessInfo.processInfo.systemUptime >= end {
                aborted = true
                kill(process.processIdentifier, SIGKILL)
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        process.waitUntilExit()
        output.fileHandleForReading.readabilityHandler = nil
        let rest = output.fileHandleForReading.readDataToEndOfFile()
        lock.lock()
        bytes.append(rest.prefix(max(0, 65536 - bytes.count)))
        let value = bytes
        lock.unlock()
        return aborted
            ? nil
            : Result(
                status: process.terminationStatus,
                output: String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            )
    }
}

protocol DaemonHUDSession: AnyObject {
    var illuminationCount: Int { get }
    var colorCheckEnabled: Bool { get }
    var displayedTone: (String, TimeInterval)? { get }
    var cancelled: Bool { get }
    func prompt(_ value: String)
    func finish(_ value: String)
}

extension DaemonHUDSession {
    var illuminationCount: Int { 1 }
    var colorCheckEnabled: Bool { false }
    var displayedTone: (String, TimeInterval)? { nil }
}

final class DaemonHUD: DaemonHUDSession {
    let colorCheckEnabled = UserDefaults(suiteName: "us.myong.mugshot")?.bool(forKey: "faceid.darkScreenFill") == true
    private var screens = 0
    var illuminationCount: Int { lock.withLock { screens } }
    private var tone: (String, TimeInterval)?
    var displayedTone: (String, TimeInterval)? { lock.withLock { tone } }
    private let process = Process(), input = Pipe(), output = Pipe(), lock = NSLock()
    private var buffer = Data(), stopped = false
    private var cancelValue = false
    private var shown = ""
    var cancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelValue
    }
    init?(path: String, lockScreen: Bool, context: String? = nil) {
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = (lockScreen ? ["--lock"] : []) + (context.map { ["--context", $0] } ?? [])
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            // The HUD is gone: without this the handler spins a core until the scan ends.
            if bytes.isEmpty { handle.readabilityHandler = nil; return }
            guard let self = self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.buffer.append(bytes)
            while let end = self.buffer.firstIndex(of: 10) {
                let reply = String(decoding: self.buffer[..<end], as: UTF8.self).trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).uppercased()
                if reply.hasPrefix("SCREENS "), let count = Int(reply.dropFirst(8)), count > 0 {
                    self.screens = count
                } else if ["AMBER", "MINT", "SKY"].contains(reply) {
                    self.tone = (reply, ProcessInfo.processInfo.systemUptime)
                } else if reply == "CANCEL" {
                    self.cancelValue = true
                }
                self.buffer.removeSubrange(...end)
            }
            if self.buffer.count > 4096 { self.buffer.removeAll() }
        }
        do { try process.run() } catch {
            output.fileHandleForReading.readabilityHandler = nil
            return nil
        }
    }
    // Watch the caller independently of camera reads, model loading and peer approval.
    // The source owns a duplicate so a late callback cannot poll a reused descriptor.
    func watchDisconnect(_ fd: Int32) -> DispatchSourceRead? {
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { return nil }
        let watch = DispatchSource.makeReadSource(fileDescriptor: copy, queue: .global(qos: .userInitiated))
        watch.setCancelHandler { close(copy) }
        watch.setEventHandler { [weak self, weak watch] in
            // One request per socket. Do not spin if the client supplied trailing bytes.
            watch?.cancel()
            if UnixSocket.disconnected(copy) { self?.prompt("QUIT") }
        }
        watch.resume()
        return watch
    }

    func prompt(_ value: String) {
        lock.withLock { sendPrompt(value) }
    }

    private func sendPrompt(_ value: String) {
        guard !stopped, shown != "QUIT" else { return }
        // Called per frame ("TURN" while the head is still): only changes are sent.
        // A second wrong shape is news, though the word is the same.
        guard value != shown || value == "SHAPE_WRONG" else { return }
        shown = value
        try? input.fileHandleForWriting.write(contentsOf: Data((value + "\n").utf8))
    }
    func finish(_ value: String) {
        let first = lock.withLock {
            guard !stopped else { return false }
            sendPrompt(value)
            stopped = true
            return true
        }
        guard first else { return }
        try? input.fileHandleForWriting.close()
        // Run off the response path. Allow the longest 1.5 s status plus the return motion.
        let end = ProcessInfo.processInfo.systemUptime + (value == "QUIT" ? 1 : 2.1)
        while process.isRunning && ProcessInfo.processInfo.systemUptime < end {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        output.fileHandleForReading.readabilityHandler = nil
    }
    deinit { finish("FAIL") }
}
