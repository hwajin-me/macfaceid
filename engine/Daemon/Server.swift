import Darwin
import Foundation

enum UnixSocket {
    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }
    static func send(_ fd: Int32, _ line: String) {
        let bytes = Array((line + "\n").utf8)
        bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                if n <= 0 { break }
                offset += n
            }
        }
    }
    static func disconnected(_ fd: Int32) -> Bool {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, 0) > 0 else { return false }
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0
            || p.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0
    }
    static func line(_ fd: Int32, seconds: Double) -> String? {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        var bytes = [UInt8]()
        while bytes.count < 1024 {
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(min(left * 1000, 1000))) >= 0 else { return nil }
            if p.revents == 0 { continue }
            var byte: UInt8 = 0
            guard recv(fd, &byte, 1, 0) == 1 else { return nil }
            if byte == 10 {
                return String(bytes: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            bytes.append(byte)
        }
        return nil
    }
}

final class DaemonServer {
    let daemon: Daemon
    private let slots = DispatchSemaphore(value: 8)
    private var parentWatch: DispatchSourceProcess?
    init(daemon: Daemon) { self.daemon = daemon }
    func handle(_ fd: Int32) {
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        guard slots.wait(timeout: .now()) == .success else {
            UnixSocket.send(fd, "ERR busy")
            close(fd)
            return
        }
        DispatchQueue.global().async {
            defer {
                close(fd)
                self.slots.signal()
            }
            var uid = uid_t()
            var gid = gid_t()
            // getpeereid uses LOCAL_PEERCRED on Darwin, never caller-supplied IDs.
            guard getpeereid(fd, &uid, &gid) == 0, uid == 0 || uid == getuid() else {
                UnixSocket.send(fd, "ERR forbidden")
                return
            }
            guard let command = UnixSocket.line(fd, seconds: 3) else {
                UnixSocket.send(fd, "ERR bad-command")
                return
            }
            UnixSocket.send(
                fd, self.daemon.handle(command, euid: uid, clientFD: fd, disconnected: { UnixSocket.disconnected(fd) }))
        }
    }
    func serve(directory: URL) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch { return 1 }
        let lockFD = open(
            directory.appendingPathComponent("daemon.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0 else { return 1 }
        defer { close(lockFD) }
        let end = ProcessInfo.processInfo.systemUptime + 8
        while flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            if ProcessInfo.processInfo.systemUptime >= end {
                Log.log("another engine is already running; exiting")
                return 0
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        let path = directory.appendingPathComponent("faceid.sock").path
        guard var address = UnixSocket.address(path) else { return 1 }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return 1 }
        defer {
            close(fd)
            unlink(path)
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else { return 1 }
        let cleanup = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        cleanup.schedule(deadline: .now(), repeating: .seconds(86400), leeway: .seconds(300))
        cleanup.setEventHandler { try? ScanHistory.prune() }
        cleanup.resume()
        defer { cleanup.cancel() }
        Log.log("daemon en écoute sur \(path)")
        SharedFaceEngine.preload()
        // The app supervises this engine (and restarts it after a crash). If the app dies, an
        // orphaned engine would keep the lock and socket, so a relaunched app could not start its
        // own: leave with the parent. A scan in progress ends with EOF and macOS shows its prompt.
        let parent = getppid()
        if parent != 1 {
            let leave: @Sendable () -> Void = {
                Log.log("parent exited; engine stopping")
                exit(0)
            }
            // Told by the kernel, not by waking every second; the slow check is only a net.
            let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
            source.setEventHandler(handler: leave)
            source.resume()
            parentWatch = source
            Thread.detachNewThread {
                while getppid() == parent { sleep(30) }
                leave()
            }
        }
        while true {
            let client = accept(fd, nil, nil)
            if client >= 0 { handle(client); continue }
            switch errno {
            case EINTR, ECONNABORTED: continue
            // Out of descriptors for a moment: not a reason to drop every scan in progress.
            case EMFILE, ENFILE: usleep(100_000)
            default: return 1
            }
        }
    }
}
