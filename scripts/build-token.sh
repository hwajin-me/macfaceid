#!/usr/bin/env bash
# Builds the token extension and its host app into Mugshot.app (Contents/Library/MugshotTokenHost.app).
# Its keychain group is what keeps other programs away from the key, and macOS only grants that to a
# provisioning profile of the signing team. Without both profiles the extension is left out.
# Usage: build-token.sh <Mugshot.app>    (profiles: Xcode's folder, or MUGSHOT_TOKEN_PROFILE_DIR)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$HERE/scripts/macos-target.sh"
APP="${1:?usage: build-token.sh <Mugshot.app>}"
HOST="$APP/Contents/Library/MugshotTokenHost.app"
EXT="$HOST/Contents/PlugIns/MugshotToken.appex"
PROFILES="${MUGSHOT_TOKEN_PROFILE_DIR:-$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles}"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
rm -rf "$HOST"

# The identity may be given by name (build-release.sh) or by fingerprint: certificates are found by
# fingerprint below.
case "${LOCAL_SIGN_IDENTITY:-}" in
  "" | [0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]*) ;;
  *) LOCAL_SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' -v name="$LOCAL_SIGN_IDENTITY" '
       $2 == name { split($1, part, " "); if (id == "") id = part[2] } END { print id }')" ;;
esac
TEAM=""
[ -z "${LOCAL_SIGN_IDENTITY:-}" ] || TEAM="$(security find-certificate -a -Z -p | awk -v id="$LOCAL_SIGN_IDENTITY" '
  /^SHA-1 hash:/ { hit = ($3 == toupper(id)) } hit && /BEGIN CERT/ { on = 1 } on { print } on && /END CERT/ { on = 0; hit = 0; id = "-" }' \
  | openssl x509 -noout -subject -nameopt multiline 2>/dev/null | sed -n 's/^ *organizationalUnitName *= //p')"

# The Developer ID profile (all devices) of this team for one bundle identifier.
profile() {
  local file
  for file in "$PROFILES"/*.provisionprofile; do
    [ -f "$file" ] && security cms -D -i "$file" -o "$WORK/p.plist" 2>/dev/null || continue
    [ "$(plutil -extract ProvisionsAllDevices raw "$WORK/p.plist" 2>/dev/null)" = true ] || continue
    [ "$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$WORK/p.plist" 2>/dev/null)" = "$TEAM.$1" ] || continue
    echo "$file"; return
  done
}
host_profile=""; ext_profile=""
if [ -n "$TEAM" ]; then
  host_profile="$(profile us.myong.mugshot.tokenhost)"; ext_profile="$(profile us.myong.mugshot.tokenhost.token)"
fi
if [ -z "$host_profile" ] || [ -z "$ext_profile" ]; then
  echo "Token extension left out: no Developer ID provisioning profiles for this signing identity."
  # A release must not lose the feature without anyone noticing.
  [ "${MUGSHOT_REQUIRE_TOKEN:-0}" != 1 ] || { echo "Set MUGSHOT_REQUIRE_TOKEN=0 to release without it." >&2; exit 1; }
  exit 0
fi

mkdir -p "$HOST/Contents/MacOS" "$EXT/Contents/MacOS"
cp "$HERE/ctktoken/host/Info.plist" "$HOST/Contents/Info.plist"
cp "$HERE/ctktoken/extension/Info.plist" "$EXT/Contents/Info.plist"
cp "$host_profile" "$HOST/Contents/embedded.provisionprofile"
cp "$ext_profile" "$EXT/Contents/embedded.provisionprofile"
swiftc -O -swift-version 5 -target "$MUGSHOT_SWIFT_TARGET" -o "$HOST/Contents/MacOS/MugshotTokenHost" \
  "$HERE/ctktoken/host/"*.swift "$HERE/ctktoken/TokenKey.swift" -framework CryptoTokenKit -framework Security
swiftc -O -swift-version 5 -target "$MUGSHOT_SWIFT_TARGET" -parse-as-library -module-name MugshotToken \
  -application-extension -Xlinker -e -Xlinker _NSExtensionMain -o "$EXT/Contents/MacOS/MugshotToken" \
  "$HERE/ctktoken/extension/"*.swift "$HERE/ctktoken/TokenKey.swift" "$HERE/menubar/EngineRequest.swift" "$HERE/engine/Core/EngineLocation.swift" \
  -framework CryptoTokenKit -framework OpenDirectory -framework Security

entitlements() { # <bundle id> <file> : identity and key group, on top of what the file has
  /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM.$1" \
    -c "Add :com.apple.developer.team-identifier string $TEAM" \
    -c "Add :keychain-access-groups array" \
    -c "Add :keychain-access-groups:0 string $TEAM.us.myong.mugshot.token" "$2" >/dev/null
}
cp "$HERE/ctktoken/extension/token.entitlements" "$WORK/ext.plist"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict/></plist>' > "$WORK/host.plist"
entitlements us.myong.mugshot.tokenhost.token "$WORK/ext.plist"
entitlements us.myong.mugshot.tokenhost "$WORK/host.plist"
# The app's own signing pass signs these again and keeps their entitlements.
codesign --force --options runtime --timestamp=none --entitlements "$WORK/ext.plist" --sign "$LOCAL_SIGN_IDENTITY" "$EXT"
codesign --force --options runtime --timestamp=none --entitlements "$WORK/host.plist" --sign "$LOCAL_SIGN_IDENTITY" "$HOST"
echo "Token extension built."
