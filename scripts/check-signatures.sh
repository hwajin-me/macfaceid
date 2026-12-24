#!/usr/bin/env bash
# Checks the signature of every Mach-O file in an app bundle (executables, the PAM module,
# the authorization plug-in, helpers, frameworks), not only the ones a script remembers to
# sign: notarization rejects the whole submission for a single unsigned or non-hardened
# binary.
#
#   bash scripts/check-signatures.sh dist/Mugshot.app            # local build
#   bash scripts/check-signatures.sh dist/Mugshot.app --release  # Developer ID release
#
# Every Mach-O must be signed and valid, and use the hardened runtime when the app is signed by
# a team. The local self-signed certificate has no team, and the hardened runtime would then
# refuse the app's own Sparkle framework. With --release the runtime is always required, and
# each file must also carry a secure timestamp and a Developer ID Application signature from the
# same team as the app.
set -euo pipefail

APP="${1:?usage: check-signatures.sh APP [--release]}"
RELEASE=false
[ "${2:-}" = "--release" ] && RELEASE=true
[ -d "$APP" ] || { echo "No bundle at $APP" >&2; exit 1; }

team() { codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }
APP_TEAM="$(team "$APP")"
RUNTIME=true
[ "$RELEASE" = false ] && [ "$APP_TEAM" = "not set" ] && RUNTIME=false
failures=0
count=0
while IFS= read -r -d '' file; do
  # Mach-O magic numbers (thin 32/64-bit either endianness, and fat/universal).
  magic="$(xxd -p -l 4 "$file" 2>/dev/null || true)"
  case "$magic" in
    feedface|cefaedfe|feedfacf|cffaedfe|cafebabe|bebafeca|cafebabf|bfbafeca) ;;
    *) continue ;;
  esac
  count=$((count + 1))
  rel="${file#"$APP"/}"
  if ! codesign --verify --strict "$file" 2>/dev/null; then
    echo "unsigned or invalid: $rel"; failures=$((failures + 1)); continue
  fi
  info="$(codesign -dv --verbose=4 "$file" 2>&1)"
  if [ "$RUNTIME" = true ] && ! grep -q '^CodeDirectory.*flags=.*runtime' <<< "$info"; then
    echo "no hardened runtime: $rel"; failures=$((failures + 1))
  fi
  if [ "$RELEASE" = true ]; then
    grep -q '^Timestamp=' <<< "$info" || { echo "no secure timestamp: $rel"; failures=$((failures + 1)); }
    grep -q '^Authority=Developer ID Application' <<< "$info" \
      || { echo "not Developer ID Application: $rel"; failures=$((failures + 1)); }
    [ "$(team "$file")" = "$APP_TEAM" ] || { echo "other team: $rel"; failures=$((failures + 1)); }
  fi
done < <(find "$APP" -type f -print0)

[ "$count" -gt 0 ] || { echo "No Mach-O files found in $APP" >&2; exit 1; }
if [ "$failures" -gt 0 ]; then
  echo "❌ $failures signature problem(s) in $count Mach-O files" >&2
  exit 1
fi
echo "✅ $count Mach-O files signed$( [ "$RELEASE" = true ] && echo ', timestamped, Developer ID')$( [ "$RUNTIME" = true ] && echo ' with the hardened runtime')"
