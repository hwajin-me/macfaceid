import Foundation
import Darwin
let a = CommandLine.arguments
let fd = socket(AF_UNIX, SOCK_STREAM, 0)
var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
let bytes = Array(a[1].utf8) + [UInt8(0)]
guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { fatalError("Socket path too long") }
withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
let result = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
guard result == 0, listen(fd, 1) == 0 else { fatalError("Socket bind/listen failed") }
defer { close(fd); unlink(a[1]) }
var pollfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
if poll(&pollfd, 1, 60_000) > 0 {
 let client = accept(fd, nil, nil)
 if client >= 0 {
  defer { close(client) }
  var b = [UInt8](repeating: 0, count: 64); _ = read(client, &b, b.count)
  _ = "OK\n".withCString { write(client, $0, 3) }
  try "contacted".write(toFile: a[2], atomically: true, encoding: .utf8)
 }
}
