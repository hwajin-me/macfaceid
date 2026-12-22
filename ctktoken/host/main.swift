import CoreServices
import Foundation

// The small app that contains the token extension; only it can register the token. It is separate
// from Mugshot because it needs a provisioning profile: were that ever invalid, macOS would refuse
// to start this helper, never Mugshot itself. Run by `mugshotctl token on|off`, as the user.
alarm(25)   // never outlive the caller, which gives up after 30 s and cleans up
switch CommandLine.arguments.dropFirst().first {
case "add":
    let plugin = Bundle.main.builtInPlugInsURL?.appendingPathComponent("MugshotToken.appex").path ?? ""
    // Inside another app's bundle macOS does not look for this one by itself; and it needs a
    // moment to learn about an extension it has not seen yet.
    LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
    for _ in 0..<10 where !FaceToken.isAvailable {
        let register = Process()
        register.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        register.arguments = ["-a", plugin]
        try? register.run()
        register.waitUntilExit()
        Thread.sleep(forTimeInterval: 1)
    }
    do { print(try FaceToken.register()) } catch {
        fputs("could not register the token: \(error)\n", stderr)
        exit(1)
    }
case "remove": FaceToken.remove()
case "status": print(FaceToken.isRegistered ? "registered" : "none")
default: exit(64)
}
