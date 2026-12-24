#!/usr/bin/env bash
# Compile les helpers natifs (HUD, caméras, regard). Aucun sudo requis.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$HERE/scripts/macos-target.sh"

echo "== Compilation faceid-hud (capsule Dynamic Island) =="
swiftc -O -target "$MUGSHOT_SWIFT_TARGET" -o "$HERE/helpers/faceid-hud" \
  "$HERE/helpers/faceid-hud.swift" "$HERE/helpers/FusionDisplay.swift" "$HERE/helpers/HUDText.swift" \
  "$HERE/helpers/PatternPad.swift" "$HERE/helpers/PatternOverlay.swift" "$HERE/engine/Core/SealLimits.swift" \
  "$HERE/engine/Core/FingerShape.swift" "$HERE/engine/Core/DrawnPattern.swift" -framework AppKit -framework QuartzCore
echo "   -> $HERE/helpers/faceid-hud"

