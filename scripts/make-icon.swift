import Foundation
let script = URL(fileURLWithPath: #filePath)
let root = script.deletingLastPathComponent().deletingLastPathComponent()
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", root.appendingPathComponent("scripts/tooling/images/main.swift").path, script.deletingPathExtension().lastPathComponent, CommandLine.arguments.dropFirst().first ?? root.appendingPathComponent("assets").path]
do { try p.run(); p.waitUntilExit(); exit(p.terminationStatus) } catch { fputs("\(error)\n", stderr); exit(1) }
