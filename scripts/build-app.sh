#!/usr/bin/env bash
# Construit Mugshot.app et son package de développement, avec identité stable.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$HERE/scripts/macos-target.sh"
APP="$HERE/build/Mugshot.app"
BUNDLE_ID="us.myong.mugshot"
DEST="/Applications/Mugshot.app"

echo "== Identité de signature persistante =="
swift "$HERE/scripts/local-signing.swift" init

echo "== Régénération du glyphe source =="
swift "$HERE/scripts/make-icon.swift"

echo "== Sparkle (auto-update) =="
bash "$HERE/scripts/fetch-sparkle.sh"

echo "== Icône (.icns) =="
swift "$HERE/scripts/make-appicon.swift"
ICONSET="$HERE/build/Mugshot.iconset"
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
SRC="$HERE/assets/appicon-1024.png"
for sz in 16 32 128 256 512; do
  sips -z $sz $sz     "$SRC" --out "$ICONSET/icon_${sz}x${sz}.png"     >/dev/null
  sips -z $((sz*2)) $((sz*2)) "$SRC" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
cp "$SRC" "$ICONSET/icon_512x512@2x.png"
if ! iconutil -c icns "$ICONSET" -o "$HERE/assets/Mugshot.icns"; then
  [ -f "$HERE/assets/Mugshot.icns" ] || exit 1
  echo "Avertissement: iconutil a échoué; réutilisation de assets/Mugshot.icns" >&2
fi

echo "== Assemblage du bundle =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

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
  <key>CFBundleShortVersionString</key> <string>1.0</string>
  <key>CFBundleVersion</key>         <string>1</string>
  <key>LSUIElement</key>             <true/>
  <key>LSMinimumSystemVersion</key>  <string>${MACOSX_DEPLOYMENT_TARGET}</string>
  <key>CFBundleDevelopmentRegion</key> <string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>en</string><string>fr</string><string>es</string><string>de</string>
    <string>it</string><string>pt-BR</string><string>nl</string><string>ja</string>
    <string>zh-Hans</string><string>ko</string><string>ru</string>
  </array>
  <key>NSLocalNetworkUsageDescription</key><string>Request an additional sudo approval from your other awake Mac on the same network.</string>
  <key>NSLocationUsageDescription</key><string>Check your selected Wi-Fi network and recognition area.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>Check your selected Wi-Fi network and recognition area.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Check the signal of your selected paired iPhone.</string>
  <key>NSCameraUsageDescription</key>
  <string>Reconnaissance faciale locale pour sudo et le déverrouillage de l’écran.</string>
</dict>
</plist>
PLIST

cp "$HERE/assets/Mugshot.icns" "$APP/Contents/Resources/Mugshot.icns"
cp "$HERE/assets/faceid-icon.png" "$APP/Contents/Resources/faceid-icon.png"
cp "$HERE/assets/menubar-icon.png" "$APP/Contents/Resources/menubar-icon.png"
mkdir -p "$APP/Contents/Frameworks"
cp -R "$HERE/vendor/sparkle/Sparkle.framework" "$APP/Contents/Frameworks/"
# daemon privilégié (SMAppService) : plist du LaunchDaemon
mkdir -p "$APP/Contents/Library/LaunchDaemons"
cp "$HERE/helpertool/us.myong.mugshot.Helper.plist" "$APP/Contents/Library/LaunchDaemons/"
# Module PAM (installé par mugshotctl / MugshotHelper, jamais par un script) et
# script de diagnostic, en lecture seule.
make -C "$HERE/pam" >/dev/null 2>&1
mkdir -p "$APP/Contents/Resources/pam" "$APP/Contents/Resources/scripts"
cp "$HERE/pam/pam_faceid.so" "$APP/Contents/Resources/pam/"
cp "$HERE/scripts/diagnose.sh" "$APP/Contents/Resources/scripts/"

echo "== Traductions (.lproj + engine.json) =="
swift "$HERE/scripts/make-i18n.swift"
cp -R "$HERE"/i18n/*.lproj "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/i18n"
cp "$HERE/i18n/engine.json" "$APP/Contents/Resources/i18n/"

bash "$HERE/scripts/build-engine.sh" "$APP/Contents/Resources/faceid/faceid" "$APP/Contents/Resources/models"

echo "== Compilation de l'app =="
swiftc -O -swift-version 5 \
  -target "$MUGSHOT_SWIFT_TARGET" \
  -o "$APP/Contents/MacOS/Mugshot" \
  "$HERE/menubar/Branding.swift" \
  "$HERE/menubar/MugshotArtwork.swift" \
  "$HERE/menubar/Onboarding.swift" \
  "$HERE/menubar/EnrollmentStream.swift" \
  "$HERE/menubar/FaceArchive.swift" "$HERE/menubar/FaceLibraryView.swift" "$HERE/menubar/SettingsView.swift" "$HERE/menubar/SecuritySettings.swift" "$HERE/engine/Core/SealLimits.swift" \
  "$HERE/menubar/LockScreenDisplaysView.swift" \
  "$HERE/menubar/SetupFlow.swift" \
  "$HERE/menubar/SetupSheet.swift" \
  "$HERE/menubar/Uninstaller.swift" \
  "$HERE/menubar/HelperManager.swift" \
  "$HERE/menubar/LoginPasswordStore.swift" \
  "$HERE/menubar/LockScreenUnlockCoordinator.swift" \
  "$HERE/menubar/DialogSignals.swift" \
  "$HERE/menubar/EngineRequest.swift" \
  "$HERE/menubar/SecurityDialogFace.swift" \
  "$HERE/menubar/LockScreenTriggerPolicy.swift" "$HERE/helpers/FusionDisplay.swift" \
  "$HERE/menubar/LockScreenSetup.swift" \
  "$HERE/menubar/LegacyAgentMigration.swift" \
  "$HERE/helpertool/HelperProtocol.swift" \
  "$HERE/menubar/RecognitionPolicy.swift" "$HERE/menubar/RecognitionEnvironment.swift" "$HERE/menubar/PreferenceSync.swift" "$HERE/menubar/PeerProof.swift" "$HERE/menubar/PeerApproval.swift" "$HERE/menubar/FaceIDApp.swift" \
  -framework AppKit -framework SwiftUI -framework AVFoundation -framework ServiceManagement -framework Security \
  -framework ApplicationServices -framework OpenDirectory \
  -F "$HERE/vendor/sparkle" -framework Sparkle \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks

echo "== Intégration système : mugshotctl, MugshotHelper, plugin d'autorisation =="
bash "$HERE/scripts/build-system-components.sh" "$APP"

echo "== Scripts exécutables =="
chmod +x "$HERE"/scripts/*.sh 2>/dev/null || true

echo "== Signature locale =="
bash "$HERE/scripts/check-macos-compat.sh" "$APP"
SIGN_ARGS=(sign "$APP")
if [ -d "$DEST" ]; then
  installed_id="$(plutil -extract CFBundleIdentifier raw "$DEST/Contents/Info.plist")"
  if [ "$installed_id" = "$BUNDLE_ID" ]; then
    SIGN_ARGS+=(--reference "$DEST")
  fi
fi
swift "$HERE/scripts/local-signing.swift" "${SIGN_ARGS[@]}"

echo "== Package de développement =="
ALLOW_UNSIGNED_PKG=1 bash "$HERE/scripts/build-pkg.sh" "$APP" "$HERE/build/Mugshot-dev.pkg"

echo
echo "Ouvre build/Mugshot-dev.pkg pour installer la version vérifiée dans Applications."
