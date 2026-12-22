import Darwin
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
let command = arguments.first ?? "daemon"
let rest = Array(arguments.dropFirst())
let status: Int32
switch command {
case "daemon": status = DaemonServer(daemon: .native()).serve(directory: Config.appDirectory)
case "verify": status = VerifyClient.run(rest)
case "selftest": status = SelftestCommand.run(rest)
case "enroll": status = EnrollCommand.run(rest)
case "library": status = LibraryCommand.run(rest)
case "diag": status = DiagCommand.run(rest)
case "benchmark": status = BenchmarkCommand.run(rest)
case "adaptive-reset":
    do {
        try Robustness.reset()
        status = 0
    } catch {
        fputs("adaptive-reset failed\n", stderr)
        status = 1
    }
case "face-data": status = FaceDataCommand.run(rest)
default:
    fputs("usage: faceid {daemon|enroll|library|verify|selftest|adaptive-reset|face-data|diag|benchmark}\n", stderr)
    status = 2
}
exit(status)
