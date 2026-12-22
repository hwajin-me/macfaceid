#!/usr/bin/env bash
# Writes the Homebrew cask for a notarized release package.
#
#   bash scripts/make-cask.sh 1.4.3 dist/Mugshot.pkg [output.rb]
#
# The cask installs the signed, notarized Mugshot.pkg from the GitHub release (the same
# package the native Installer uses: app, PAM module, authorization plug-in, guard) and
# removes every system component on `brew uninstall`. Publish the file in the tap repository
# (RELEASE_TAP, default hwajin-me/homebrew-tap) as Casks/mugshot.rb.
set -euo pipefail

VERSION="${1:?usage: make-cask.sh VERSION PKG [OUTPUT]}"
PKG="${2:?usage: make-cask.sh VERSION PKG [OUTPUT]}"
OUT="${3:-dist/mugshot.rb}"
REPO="${RELEASE_REPO:-hwajin-me/macfaceid}"

[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected a numeric semantic version" >&2; exit 1; }
[ -f "$PKG" ] || { echo "No package at $PKG" >&2; exit 1; }
# Only a notarized, stapled Developer ID package goes into a cask: Homebrew users get no
# Gatekeeper override. MAKE_CASK_DRY_RUN=1 skips this to check the cask's syntax only.
if [ "${MAKE_CASK_DRY_RUN:-0}" = 1 ]; then
  echo "Dry run: signature and notarization checks skipped; do not publish this cask." >&2
else
  pkgutil --check-signature "$PKG" | grep -q 'Developer ID Installer' \
    || { echo "$PKG is not signed with a Developer ID Installer certificate" >&2; exit 1; }
  xcrun stapler validate "$PKG" >/dev/null 2>&1 \
    || { echo "$PKG has no stapled notarization ticket" >&2; exit 1; }
  spctl --assess --type install "$PKG" >/dev/null 2>&1 \
    || { echo "Gatekeeper rejects $PKG" >&2; exit 1; }
fi

SHA="$(shasum -a 256 "$PKG" | awk '{print $1}')"
mkdir -p "$(dirname "$OUT")"
cat > "$OUT" <<EOF
# typed: strict
# frozen_string_literal: true

cask "mugshot" do
  version "$VERSION"
  sha256 "$SHA"

  url "https://github.com/$REPO/releases/download/v#{version}/Mugshot.pkg"
  name "Mugshot"
  desc "Face recognition for sudo, administrator dialogs and the lock screen"
  homepage "https://github.com/$REPO"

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
EOF
echo "Cask written to $OUT (sha256 $SHA)"
