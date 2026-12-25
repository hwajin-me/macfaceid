#!/usr/bin/env bash
# Signs the notarized DMG with the Sparkle EdDSA key, adds the entry to the update feed and,
# with --publish, uploads the DMG and installer package to the tap and pushes the feed.
#
#   scripts/sparkle-deploy.sh                 # sign and print the feed entry (no changes made)
#   scripts/sparkle-deploy.sh --publish       # upload both artifacts and push updates/mugshot.xml
#
# Needs: dist/Mugshot.dmg from build-release.sh, the Sparkle key in the login keychain, gh auth
# for hwajin-me/homebrew-tap, and a section for the version in .github/assets/CHANGELOG.md.
#
# If macOS refuses the keychain item (exit 3), approve sign_update once in a GUI terminal:
#   vendor/sparkle/bin/sign_update dist/Mugshot.dmg   → click "Always Allow".
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$HERE"
PUBLISH=0
[ "${1:-}" = "--publish" ] && PUBLISH=1

APP="$HERE/dist/Mugshot.app"
DMG="$HERE/dist/Mugshot.dmg"
PKG="$HERE/dist/Mugshot.pkg"
SIGN="$HERE/vendor/sparkle/bin/sign_update"
TAP="hwajin-me/homebrew-tap"
TAG_PREFIX="mugshot-v"
[ -f "$DMG" ] || { echo "❌ $DMG missing: run scripts/build-release.sh first" >&2; exit 1; }
[ -x "$SIGN" ] || { echo "❌ $SIGN missing: run scripts/fetch-sparkle.sh" >&2; exit 1; }

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
if [ "$PUBLISH" = 1 ]; then
  [ -f "$PKG" ] || { echo "❌ $PKG missing: run scripts/build-release.sh first" >&2; exit 1; }
  swift "$HERE/scripts/verify-release.swift" "$VERSION" "$BUILD"
fi
# The DMG must be the one built from this app: its stapled ticket names the same version.
xcrun stapler validate "$DMG" >/dev/null 2>&1 || { echo "❌ $DMG is not stapled" >&2; exit 1; }

OUT="$("$SIGN" "$DMG" 2>&1)" || true
if ! printf '%s' "$OUT" | grep -q 'edSignature='; then
  if printf '%s' "$OUT" | grep -q 'blocked access to the Keychain'; then
    echo "❌ macOS blocks the Sparkle key for this process (exit 3). Approve it once in a GUI terminal:" >&2
    echo "   vendor/sparkle/bin/sign_update dist/Mugshot.dmg   (click Always Allow)" >&2
    exit 3
  fi
  echo "❌ sign_update failed: $OUT" >&2
  exit 1
fi
SIG="$(printf '%s' "$OUT" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
LEN="$(printf '%s' "$OUT" | sed -n 's/.*length="\([0-9]*\)".*/\1/p')"
[ "$LEN" = "$(stat -f%z "$DMG")" ] || { echo "❌ signed length $LEN does not match the DMG" >&2; exit 1; }
echo "signed $VERSION ($BUILD): length $LEN"

NOTES="$(awk -v v="$VERSION" '
  $0 ~ "^## \\[" v "\\]" { on = 1; next }
  on && /^## \[/ { exit }
  on && NF { print }' .github/assets/CHANGELOG.md)"
[ -n "$NOTES" ] || { echo "❌ no CHANGELOG section for $VERSION" >&2; exit 1; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
gh repo clone "$TAP" "$T/tap" -- -q
python3 - "$T/tap/updates/mugshot.xml" "$VERSION" "$BUILD" "$LEN" "$SIG" "$NOTES" "$TAG_PREFIX" <<'PY'
import email.utils, html, sys, xml.dom.minidom
path, version, build, length, sig, notes, prefix = sys.argv[1:8]
s = open(path, encoding="utf-8").read()
if f"<sparkle:shortVersionString>{version}</sparkle:shortVersionString>" in s:
    sys.exit(f"feed already lists {version}")
item = f'''        <item>
            <title>{version}</title>
            <pubDate>{email.utils.formatdate(localtime=False, usegmt=True)}</pubDate>
            <sparkle:version>{build}</sparkle:version>
            <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
            <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
            <enclosure url="https://github.com/hwajin-me/homebrew-tap/releases/download/{prefix}{version}/Mugshot.dmg" length="{length}" type="application/octet-stream" sparkle:edSignature="{sig}"/>
            <description>&lt;pre&gt;{html.escape(notes)}&lt;/pre&gt;</description>
        </item>
'''
i = s.index("        <item>")
s = s[:i] + item + s[i:]
xml.dom.minidom.parseString(s.encode("utf-8"))
open(path, "w", encoding="utf-8").write(s)
PY
echo "feed entry for $VERSION added in $T/tap"

if [ "$PUBLISH" = 0 ]; then
  echo "dry run: nothing uploaded or pushed. Re-run with --publish."
  exit 0
fi
gh release create "$TAG_PREFIX$VERSION" "$DMG" "$PKG" --repo "$TAP" --title "Mugshot $VERSION" --notes "Mugshot $VERSION. Changelog in the update feed."
git -C "$T/tap" add updates/mugshot.xml
git -C "$T/tap" -c user.name="Hwajin Lee" commit -q -m "Add Mugshot $VERSION to update feed

Co-Authored-By: Claude Haiku 5.5 <noreply@anthropic.com>"
git -C "$T/tap" push -q origin HEAD:main
for artifact in Mugshot.dmg Mugshot.pkg; do
  curl -fsSL --max-time 60 -o /dev/null -w "$artifact %{http_code} %{size_download} bytes\n" \
    "https://github.com/$TAP/releases/download/$TAG_PREFIX$VERSION/$artifact"
done
echo "published Mugshot $VERSION"
