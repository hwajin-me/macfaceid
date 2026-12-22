import AppKit
let args = CommandLine.arguments
 guard args.count == 3 else { fatalError("usage: make-dmg-layout.swift <mount> <app-name>") }
func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
let source = """
tell application "Finder"
 set diskFolder to POSIX file \(quoted(args[1])) as alias
 open diskFolder
 tell container window of diskFolder
  set current view to icon view
  set toolbar visible to false
  set statusbar visible to false
  set bounds to {200, 120, 800, 460}
  set arrangement of icon view options to not arranged
  set icon size of icon view options to 112
  set background picture of icon view options to file ".background:background.tiff" of diskFolder
  set position of item \(quoted(args[2])) to {150, 155}
  set position of item "Applications" to {450, 155}
  close
 end tell
 update diskFolder without registering applications
end tell
"""
var error: NSDictionary?
NSAppleScript(source: source)!.executeAndReturnError(&error)
if let error { fputs("Finder layout failed: \(error)\n", stderr); exit(1) }
