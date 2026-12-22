#!/usr/bin/env bash
# Compile les helpers natifs (HUD, caméras, regard). Aucun sudo requis.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$HERE/scripts/macos-target.sh"

echo "== Compilation faceid-hud (capsule Dynamic Island) =="
swiftc -O -target "$MUGSHOT_SWIFT_TARGET" -o "$HERE/helpers/faceid-hud" \
  "$HERE/helpers/faceid-hud.swift" "$HERE/helpers/FusionDisplay.swift" -framework AppKit -framework QuartzCore
echo "   -> $HERE/helpers/faceid-hud"

swiftc -O -target "$MUGSHOT_SWIFT_TARGET" -o "$HERE/helpers/gaze-check" "$HERE/helpers/gaze-check.swift" -framework Vision
"$HERE/helpers/gaze-check" --self-test
