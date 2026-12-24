#!/usr/bin/env bash
# Builds Mugshot's native system integration into an app bundle:
#   Contents/MacOS/mugshotctl                         signed installer/manager CLI
#   Contents/MacOS/MugshotHelper                      SMAppService daemon (same installer code)
#   Contents/Resources/authorization/MugshotAuth.bundle   Authorization Plugin
# Nothing here installs anything: installation is done by those binaries.
# Usage: build-system-components.sh <Mugshot.app>
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$HERE/scripts/macos-target.sh"
APP="${1:?usage: build-system-components.sh <Mugshot.app>}"
ARCH="${MUGSHOT_SWIFT_TARGET%%-*}"
INSTALLER_CORE=("$HERE/installer/PAMConfig.swift" "$HERE/installer/AuthorizationRules.swift"
                "$HERE/installer/SealEntry.swift" "$HERE/engine/Core/SealLimits.swift" "$HERE/installer/Guard.swift" "$HERE/installer/SystemInstaller.swift")

mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target "$MUGSHOT_SWIFT_TARGET" \
  -o "$APP/Contents/MacOS/mugshotctl" \
  "${INSTALLER_CORE[@]}" "$HERE/installer/PackageScripts.swift" "$HERE/installer/TokenIdentity.swift" "$HERE/installer/TokenPairing.swift" "$HERE/installer/FullUninstaller.swift" \
  "$HERE/installer/main.swift" \
  -framework Foundation -framework Security

swiftc -O -swift-version 5 -target "$MUGSHOT_SWIFT_TARGET" \
  -o "$APP/Contents/MacOS/MugshotHelper" \
  "$HERE/helpertool/main.swift" "$HERE/helpertool/HelperProtocol.swift" "$HERE/helpertool/CodesignCheck.swift" \
  "$HERE/helpertool/FailureStore.swift" "$HERE/engine/Core/FailureLimit.swift" \
  "${INSTALLER_CORE[@]}" "$HERE/installer/PackageScripts.swift" "$HERE/installer/TokenIdentity.swift" \
  "$HERE/installer/TokenPairing.swift" "$HERE/installer/FullUninstaller.swift" \
  -framework Foundation -framework Security

PLUGIN="$APP/Contents/Resources/authorization/MugshotAuth.bundle"
rm -rf "$PLUGIN"
mkdir -p "$PLUGIN/Contents/MacOS"
cp "$HERE/authplugin/Info.plist" "$PLUGIN/Contents/Info.plist"
clang -O2 -Wall -Wextra -Werror -bundle -arch "$ARCH" \
  -mmacosx-version-min="$MACOSX_DEPLOYMENT_TARGET" \
  -framework CoreFoundation -framework Security -framework SystemConfiguration -lbsm \
  -o "$PLUGIN/Contents/MacOS/MugshotAuth" "$HERE/authplugin/MugshotAuth.c"
bash "$HERE/scripts/build-token.sh" "$APP"
