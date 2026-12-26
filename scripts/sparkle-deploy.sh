#!/usr/bin/env bash
# Sign the notarized DMG and verify its appcast against the bundled Sparkle key.
# With --publish the tap's release workflow updates the feed and cask from the three assets.
# Run after scripts/build-release.sh, with gh authenticated and the signing key available.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$HERE"
PUBLISH=0
case "${1:-}" in
  --publish) PUBLISH=1 ;;
  "") ;;
  *) echo "Usage: $0 [--publish]" >&2; exit 2 ;;
esac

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
# A dry run also requires a stapled disk image.
xcrun stapler validate "$DMG" >/dev/null 2>&1 || { echo "❌ $DMG is not stapled" >&2; exit 1; }

if ! OUT="$("$SIGN" "$DMG" 2>&1)"; then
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
[ -n "$SIG" ] || { echo "Missing Sparkle signature" >&2; exit 1; }
PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$APP/Contents/Info.plist")"
swift scripts/verify-update.swift "$DMG" "$PUBLIC_KEY" "$SIG"
echo "signed $VERSION ($BUILD): length $LEN"

NOTES="$(awk -v v="$VERSION" '
  $1 == "##" && $2 == "[" v "]" { on = 1; next }
  on && /^## \[/ { exit }
  on && NF { print }' .github/assets/CHANGELOG.md)"
[ -n "$NOTES" ] || { echo "❌ no CHANGELOG section for $VERSION" >&2; exit 1; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
gh api "repos/$TAP/contents/updates/mugshot.xml" -H "Accept: application/vnd.github.raw+json" > "$T/live.xml"
swift scripts/release-check.swift monotonic "$BUILD" "$T/live.xml"

URL="https://github.com/$TAP/releases/download/$TAG_PREFIX$VERSION"
python3 - "$T" "$VERSION" "$BUILD" "$LEN" "$SIG" "$NOTES" "$URL" <<'PYTHON'
import email.utils
import html
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

directory, version, build, length, signature, notes, url = sys.argv[1:]
sparkle = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", sparkle)
ns = "{" + sparkle + "}"
feed = ET.parse(Path(directory) / "live.xml")
channel = feed.find("channel")
if channel is None or not channel.findall("item"):
    sys.exit("Missing live Sparkle items")
for previous in channel.findall("item"):
    if previous.findtext(ns + "shortVersionString") == version:
        sys.exit(f"Feed already lists {version}")
    channel.remove(previous)

item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = version
ET.SubElement(item, "pubDate").text = email.utils.formatdate(usegmt=True)
ET.SubElement(item, ns + "version").text = build
ET.SubElement(item, ns + "shortVersionString").text = version
ET.SubElement(item, ns + "minimumSystemVersion").text = "14.0"
ET.SubElement(item, ns + "hardwareRequirements").text = "arm64"
ET.SubElement(item, "enclosure", {
    "url": url + "/Mugshot.dmg", "length": length,
    "type": "application/octet-stream", ns + "edSignature": signature,
})
ET.SubElement(item, "description").text = f"<pre>{html.escape(notes)}</pre>"
feed.write(Path(directory) / "appcast.xml", encoding="utf-8", xml_declaration=True)
PYTHON

if [ "$PUBLISH" = 0 ]; then
  cat "$T/appcast.xml"
  exit 0
fi
gh release create "$TAG_PREFIX$VERSION" "$DMG" "$PKG" "$T/appcast.xml" \
  --repo "$TAP" --title "Mugshot $VERSION" --notes "$NOTES" --latest=false
for artifact in Mugshot.dmg Mugshot.pkg appcast.xml; do
  curl -fsSL --max-time 60 -o /dev/null -w "$artifact %{http_code} %{size_download} bytes\n" "$URL/$artifact"
done
echo "published Mugshot $VERSION"
