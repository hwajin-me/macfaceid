#!/usr/bin/env bash
# Construit Mugshot.app AUTONOME : moteur Swift + Core ML + modèles + helpers +
# module PAM, tout embarqué. Aucune dépendance au dossier projet .
# (Signature locale persistante ici ; Developer ID + notarisation = build-release.sh.)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$HERE/scripts/macos-target.sh"
cd "$HERE"
APP="$HERE/dist/Mugshot.app"
RES="$APP/Contents/Resources"
BUNDLE_ID="us.myong.mugshot"
MARKETING_VERSION="${MARKETING_VERSION:-2.0.0}"   # ex: 1.0.1 (surchargé par release.sh)
BUILD_VERSION="${BUILD_VERSION:-1}"             # entier monotone (Sparkle compare ceci)
swift "$HERE/scripts/local-signing.swift" init

echo "══ 1/6  Prérequis (modèles, helpers, module PAM, assets, i18n) ══"
bash scripts/build-helpers.sh >/dev/null
bash scripts/fetch-sparkle.sh >/dev/null
make -C pam >/dev/null
swift scripts/make-icon.swift >/dev/null
swift scripts/make-appicon.swift >/dev/null
swift scripts/make-i18n.swift >/dev/null
ICONSET="$HERE/dist/Mugshot.iconset"; rm -rf "$ICONSET"; mkdir -p "$ICONSET"
SRC="$HERE/assets/appicon-1024.png"
for sz in 16 32 128 256 512; do
  sips -z $sz $sz "$SRC" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sips -z $((sz*2)) $((sz*2)) "$SRC" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
cp "$SRC" "$ICONSET/icon_512x512@2x.png"
if ! iconutil -c icns "$ICONSET" -o "$HERE/assets/Mugshot.icns"; then
  [ -f "$HERE/assets/Mugshot.icns" ] || exit 1
  echo "Avertissement: iconutil a échoué; réutilisation de assets/Mugshot.icns" >&2
fi

echo '== Native Swift engine =='
ENGINE_STAGE="$(mktemp -d)"
trap 'rm -rf "$ENGINE_STAGE"' EXIT
bash scripts/build-engine.sh "$ENGINE_STAGE/faceid" "$ENGINE_STAGE/models"

echo "══ 3/6  Compilation de l'app Swift ══"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$RES"
swiftc -O -swift-version 5 -target "$MUGSHOT_SWIFT_TARGET" -o "$APP/Contents/MacOS/Mugshot" \
  installer/PAMConfig.swift menubar/Branding.swift menubar/MugshotArtwork.swift menubar/Onboarding.swift menubar/EnrollmentStream.swift \
  menubar/FaceArchive.swift menubar/HistorySync.swift menubar/AuthHistoryView.swift menubar/FaceLibraryView.swift menubar/SettingsPolicy.swift menubar/SettingsView.swift menubar/SecuritySettings.swift menubar/FaceSettings.swift menubar/FingerShapeSettings.swift menubar/PatternSettings.swift helpers/PatternPad.swift menubar/FeaturePolicy.swift menubar/FeatureDiagnostics.swift engine/Core/SealLimits.swift engine/Core/FingerShape.swift engine/Core/DrawnPattern.swift menubar/SetupFlow.swift menubar/SetupSheet.swift menubar/Uninstaller.swift \
  menubar/HelperManager.swift menubar/LoginPasswordStore.swift menubar/LockScreenUnlockCoordinator.swift menubar/DialogSignals.swift menubar/EngineRequest.swift engine/Core/EngineLocation.swift menubar/SecurityDialogFace.swift menubar/LockScreenSetup.swift \
  menubar/LockScreenTriggerPolicy.swift menubar/LockScreenDisplaysView.swift helpers/FusionDisplay.swift helpers/HUDText.swift \
  menubar/LegacyAgentMigration.swift \
  helpertool/HelperProtocol.swift engine/Core/CameraStandby.swift menubar/RecognitionPolicy.swift menubar/RecognitionEnvironment.swift menubar/PreferenceSync.swift menubar/PeerProof.swift menubar/PeerApproval.swift menubar/NotchHaptics.swift menubar/FaceIDApp.swift \
  -framework AppKit -framework SwiftUI -framework AVFoundation -framework ServiceManagement -framework Security \
  -framework ApplicationServices -framework OpenDirectory \
  -F "$HERE/vendor/sparkle" -framework Sparkle \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks
# Intégration système native : mugshotctl, daemon privilégié (SMAppService + XPC),
# plugin d'autorisation. Aucun script d'installation n'est embarqué.
bash "$HERE/scripts/build-system-components.sh" "$APP"

echo "══ 4/6  Info.plist ══"
# Only a release updates itself: a local build must not replace itself with the public one.
# The feed is an asset of the latest GitHub release. The private half of the key stays in the
# release Mac's keychain (vendor/sparkle/bin/generate_keys).
UPDATE_KEYS=""
if [ "${MUGSHOT_UPDATES:-0}" = "1" ]; then
  UPDATE_KEYS="  <key>SUFeedURL</key><string>https://raw.githubusercontent.com/hwajin-me/homebrew-tap/main/updates/mugshot.xml</string>
  <key>SUPublicEDKey</key><string>E8X+WnrZTks/v9yjVE4jhWoeyfL6UwAKPdVmlXkBqVI=</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>"
fi
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>            <string>Mugshot</string>
  <key>CFBundleDisplayName</key>     <string>Mugshot</string>
  <key>CFBundleIdentifier</key>      <string>${BUNDLE_ID}</string>
  <key>CFBundleExecutable</key>      <string>Mugshot</string>
  <key>CFBundleURLTypes</key>
  <array><dict><key>CFBundleURLName</key><string>${BUNDLE_ID}.setup</string>
    <key>CFBundleURLSchemes</key><array><string>mugshot</string></array></dict></array>
  <key>CFBundleIconFile</key>        <string>Mugshot</string>
  <key>CFBundlePackageType</key>     <string>APPL</string>
  <key>CFBundleShortVersionString</key> <string>${MARKETING_VERSION}</string>
  <key>CFBundleVersion</key>         <string>${BUILD_VERSION}</string>
  <key>LSUIElement</key>             <true/>
  <key>LSMinimumSystemVersion</key>  <string>${MACOSX_DEPLOYMENT_TARGET}</string>
  <key>NSBonjourServices</key><array><string>_mugshot._tcp</string></array>
  <key>NSLocalNetworkUsageDescription</key><string>Request an additional sudo approval from your other awake Mac on the same network.</string>
  <key>NSLocationUsageDescription</key><string>Check your selected Wi-Fi network and recognition area.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>Check your selected Wi-Fi network and recognition area.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Check the signal of your selected paired iPhone.</string>
  <key>NSCameraUsageDescription</key>
  <string>Reconnaissance faciale locale pour sudo et le déverrouillage de l’écran.</string>
${UPDATE_KEYS}
</dict>
</plist>
PLIST

echo "══ 5/6  Ressources embarquées ══"
mkdir -p "$APP/Contents/Frameworks"
cp -R "$HERE/vendor/sparkle/Sparkle.framework" "$APP/Contents/Frameworks/"   # auto-update
mkdir -p "$APP/Contents/Library/LaunchDaemons"
cp "$HERE/helpertool/us.myong.mugshot.Helper.plist" "$APP/Contents/Library/LaunchDaemons/"  # daemon root
cp "$HERE/assets/Mugshot.icns" "$RES/Mugshot.icns"
cp "$HERE/assets/faceid-icon.png" "$RES/faceid-icon.png"
cp "$HERE/assets/menubar-icon.png" "$RES/menubar-icon.png"
mkdir -p "$RES/faceid"
cp "$ENGINE_STAGE/faceid" "$RES/faceid/faceid"
mkdir -p "$RES/helpers" "$RES/assets" "$RES/models" "$RES/pam" "$RES/scripts"
cp "$HERE/helpers/faceid-hud" "$RES/helpers/"
cp "$HERE/assets/faceid-icon.png" "$RES/assets/"
# Icône du dialogue de repli osascript. Elle venait de assets/FaceID.icns, reliquat de
# l'ancien nom du projet ; Mugshot.icns est régénérée à chaque build depuis la même
# source (appicon-1024.png).
cp "$HERE/assets/Mugshot.icns" "$RES/assets/faceid-icon.icns"
cp -R "$ENGINE_STAGE/models/"*.mlmodelc "$RES/models/"
cp "$HERE/pam/pam_faceid.so" "$RES/pam/"
# diagnose.sh répond à « pourquoi sudo ne me demande pas mon visage ? ». Il n'était pas
# embarqué : il fallait cloner le dépôt pour l'obtenir.
cp "$HERE/scripts/diagnose.sh" "$RES/scripts/"
cp -R "$HERE"/i18n/*.lproj "$RES/"
mkdir -p "$RES/i18n"
cp "$HERE/i18n/engine.json" "$RES/i18n/"      # invites du moteur, hors bundle Swift

echo "══ 6/6  Signature persistante ══"
bash "$HERE/scripts/check-macos-compat.sh" "$APP"
SIGN_ARGS=(sign "$APP")
# A separately installed upstream bundle is not a previous build of this fork.
if [ -d /Applications/Mugshot.app ]; then
  installed_id="$(plutil -extract CFBundleIdentifier raw /Applications/Mugshot.app/Contents/Info.plist 2>/dev/null || true)"
  if [ "$installed_id" = "$BUNDLE_ID" ]; then
    SIGN_ARGS+=(--reference /Applications/Mugshot.app)
  fi
fi
if [ "${MUGSHOT_ALLOW_DEVELOPMENT_MIGRATION:-0}" = "1" ]; then
  SIGN_ARGS+=(--allow-development-migration)
fi
swift "$HERE/scripts/local-signing.swift" "${SIGN_ARGS[@]}"
# Every Mach-O in the bundle must be signed with the hardened runtime (the release adds
# timestamps and Developer ID on top): a forgotten binary fails here, not at notarization.
bash "$HERE/scripts/check-signatures.sh" "$APP"

SIZE=$(du -sh "$APP" | cut -f1)
echo
echo "✅ Mugshot.app autonome ($SIZE) : $APP"
