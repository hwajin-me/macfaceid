import AppKit
let args = CommandLine.arguments
 guard args.count == 3 else { fatalError("usage: make-dmg-layout.swift <mount> <app-name>") }
func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
let source = """
tell application "Finder"
 -- An alias has no container window: ask Finder for its own item (the disk).
 set diskFolder to item (POSIX file \(quoted(args[1])) as alias)
 open diskFolder
 delay 1
 -- Recent Finder versions refuse some of these inside "tell container window".
 set w to container window of diskFolder
 set current view of w to icon view
 delay 1
 set toolbar visible of w to false
 set statusbar visible of w to false
 set bounds of w to {200, 120, 800, 460}
 set arrangement of icon view options of w to not arranged
 set icon size of icon view options of w to 112
 set background picture of icon view options of w to file ".background:background.tiff" of diskFolder
 set position of item \(quoted(args[2])) of diskFolder to {150, 155}
 set position of item "Applications" of diskFolder to {450, 155}
 close w
 update diskFolder without registering applications
end tell
"""
var error: NSDictionary?
NSAppleScript(source: source)!.executeAndReturnError(&error)
if let error { fputs("Finder layout failed: \(error)\n", stderr); exit(1) }
