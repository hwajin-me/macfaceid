# typed: strict
# frozen_string_literal: true

cask "mugshot" do
  version "2.0.1"
  sha256 "ea70fcb9a7b4e9ad90c386d4e1353f5011c5c5816de27671787fd6b3415b6ad7"

  url "https://github.com/hwajin-me/macfaceid/releases/download/v#{version}/Mugshot.pkg"
  name "Mugshot"
  desc "Face recognition for sudo, administrator dialogs and the lock screen"
  homepage "https://github.com/hwajin-me/macfaceid"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"

  pkg "Mugshot.pkg"

  # System components first (authorization rules, PAM module, guard), with the app's own
  # uninstaller, so sudo and administrator prompts are back to stock before files go. Not
  # --all: Homebrew runs this for an upgrade too, which must keep the enrolled face, the
  # stored password and the permissions.
  uninstall early_script: {
              executable:   "/Applications/Mugshot.app/Contents/MacOS/mugshotctl",
              args:         ["uninstall"],
              sudo:         true,
              must_succeed: true,
            },
            launchctl:    "us.myong.mugshot.guard",
            signal:       ["TERM", "us.myong.mugshot"],
            pkgutil:      "us.myong.mugshot.app",
            delete:       "/Applications/Mugshot.app"

  zap trash: [
    "~/Library/Application Support/faceid",
    "~/Library/Preferences/us.myong.mugshot.plist",
  ]

  caveats <<~EOS
    Open Mugshot once to enroll your face. Touch ID and your password keep working:
    Face ID only replaces them when it recognises you.

    To also erase the stored login password and your faces, use "Uninstall Mugshot..." in
    the app before you uninstall the cask.
  EOS
end
