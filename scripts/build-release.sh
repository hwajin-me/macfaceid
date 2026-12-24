#!/usr/bin/env bash
# Build de DISTRIBUTION : app autonome + signature Developer ID + hardened runtime
# + notarisation Apple + staple + DMG. Résultat : téléchargeable sans avertissement.
#
# Prérequis (une fois) :
#   1. Certificat "Developer ID Application" installé
#        (Xcode › Settings › Accounts › Manage Certificates › + › Developer ID Application)
#   1-bis. Certificat "Developer ID Installer" (même écran) pour signer le .pkg. C'est
#        une identité DISTINCTE : `productsign` refuse une identité d'application pour
#        un paquet. Sans elle, mettre BUILD_PKG=0.
#   2. Profil notarytool enregistré dans le trousseau :
#        xcrun notarytool store-credentials faceid \
#           --apple-id "TON_APPLE_ID" --team-id "TEAM_ID" --password "MOT_DE_PASSE_APP"
#      (mot de passe d'app : appleid.apple.com › Sécurité › Mots de passe pour app)
#
# Usage :
#   DEV_ID="Developer ID Application: Ton Nom (TEAMID)" ./scripts/build-release.sh
set -euo pipefail
: "${MARKETING_VERSION:?Set MARKETING_VERSION for the release}"
: "${BUILD_VERSION:?Set the increasing BUILD_VERSION}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$HERE"
BUILD_COMMIT="$(git rev-parse HEAD)"
[ -z "$(git status --porcelain)" ] || { echo 'Commit the source before building a public release' >&2; exit 1; }
APP="$HERE/dist/Mugshot.app"
ENT="$HERE/packaging/entitlements.plist"
DMG="$HERE/dist/Mugshot.dmg"
PKG="$HERE/dist/Mugshot.pkg"
NOTARY_PROFILE="${NOTARY_PROFILE:-faceid}"

# Identité : arg DEV_ID, sinon on tente de détecter le certificat Developer ID Application.
DEV_ID="${DEV_ID:-$(security find-identity -v -p codesigning 2>/dev/null \
  | grep 'Developer ID Application' | head -1 | sed -E 's/.*"(.*)"/\1/')}"
[ -n "$DEV_ID" ] || { echo "❌ Aucun certificat 'Developer ID Application'. Crée-le dans Xcode."; exit 1; }
echo "Signature avec : $DEV_ID"
# Preflight: everything notarization needs is checked before anything is built, so a
# missing certificate or credential fails in seconds instead of after the build.
if [ "${BUILD_PKG:-1}" != "0" ]; then
  security find-identity -v 2>/dev/null | grep -q 'Developer ID Installer' \
    || { echo "❌ No 'Developer ID Installer' certificate (Xcode › Settings › Accounts › Manage Certificates), or set BUILD_PKG=0."; exit 1; }
fi
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
  || { echo "❌ No notarytool profile '$NOTARY_PROFILE': run xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <id> --team-id <team>."; exit 1; }

# Submits a file, waits, and on anything but Accepted prints Apple's log and stops.
notarize() {
  local file="$1" out="" id="" status="" answer try
  # Only a missing answer (network) is tried again; a verdict from Apple is final. A file that
  # already has an id is waited for, not sent again.
  for try in 1 2 3 4 5; do
    if [ -n "$id" ]; then
      out="$(xcrun notarytool wait "$id" --keychain-profile "$NOTARY_PROFILE" --output-format json)" || true
    else
      out="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)" || true
    fi
    answer="$(plutil -extract id raw -o - - <<< "$out" 2>/dev/null)" && id="$answer"
    status="$(plutil -extract status raw -o - - <<< "$out" 2>/dev/null)" || status=""
    case "$status" in Accepted|Invalid|Rejected) break ;; esac
    [ "$try" = 5 ] && break
    echo "$(basename "$file"): no answer from Apple, trying again ($try/5)" >&2
    sleep "${NOTARY_RETRY_DELAY:-20}"
  done
  echo "$(basename "$file"): ${status:-no answer} ${id:+($id)}"
  if [ "$status" != "Accepted" ]; then
    [ -n "$id" ] && xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || echo "$out"
    echo "❌ Notarization of $(basename "$file") was not accepted" >&2
    exit 1
  fi
}

echo "══ 1  Assemblage de l'app autonome ══"
MUGSHOT_UPDATES=1 MUGSHOT_REQUIRE_TOKEN="${MUGSHOT_REQUIRE_TOKEN:-1}" LOCAL_SIGN_IDENTITY="$DEV_ID" MUGSHOT_ALLOW_DEVELOPMENT_MIGRATION=1 bash scripts/build-standalone.sh

echo "══ 2  Signature inside-out (Developer ID + hardened runtime) ══"
codesign --force --timestamp --options runtime --identifier faceid --entitlements "$HERE/packaging/engine-entitlements.plist" --sign "$DEV_ID" "$APP/Contents/Resources/faceid/faceid"
# b) exécutables + module PAM (avec entitlements caméra)
for b in \
         "$APP/Contents/Resources/helpers/faceid-hud" \
         "$APP/Contents/Resources/pam/pam_faceid.so"; do
  codesign --force --timestamp --options runtime --entitlements "$ENT" --sign "$DEV_ID" "$b"
done
# b-ter) daemon privilégié (hardened runtime, pas d'entitlements caméra). Signé à part
#        car c'est un 2e Mach-O dans Contents/MacOS que la signature du bundle n'englobe pas.
codesign --force --timestamp --options runtime --sign "$DEV_ID" "$APP/Contents/MacOS/MugshotHelper"
# b-quater) mugshotctl (installateur signé, aussi pre/postinstall du paquet) et plugin
#           d'autorisation. Le plugin n'accepte qu'un moteur signé par le même certificat.
codesign --force --timestamp --options runtime --sign "$DEV_ID" "$APP/Contents/MacOS/mugshotctl"
codesign --force --timestamp --options runtime --sign "$DEV_ID" \
  "$APP/Contents/Resources/authorization/MugshotAuth.bundle"
# b-bis) Sparkle : sous-bundles d'abord (on préserve leurs entitlements, ex. le
#        Downloader.xpc sandboxé + réseau), puis le framework. Surtout PAS de --deep.
FW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for comp in "$FW/XPCServices/Downloader.xpc" \
            "$FW/XPCServices/Installer.xpc" \
            "$FW/Autoupdate" \
            "$FW/Updater.app"; do
  codesign --force --timestamp --options runtime \
    --preserve-metadata=entitlements --sign "$DEV_ID" "$comp"
done
codesign --force --timestamp --options runtime --sign "$DEV_ID" \
  "$APP/Contents/Frameworks/Sparkle.framework"

# c) l'app elle-même, en dernier
if [ -n "${MUGSHOT_PROFILE:-}" ]; then
  codesign --force --timestamp --options runtime --preserve-metadata=entitlements --sign "$DEV_ID" "$APP"
else
  codesign --force --timestamp --options runtime --entitlements "$ENT" --sign "$DEV_ID" "$APP"
fi

echo "══ 3  Vérification ══"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | tail -3
swift "$HERE/scripts/bundle-permissions.swift" "$APP"
# Every Mach-O, not only the ones listed above: one unsigned helper fails notarization.
bash "$HERE/scripts/check-signatures.sh" "$APP" --release

echo "══ 4  DMG ══"
# Ship the /Applications symlink so the window shows the usual drag-to-install layout.
# Running the app straight from the mounted image half-works and then breaks: the
# privileged helper is registered from a path that disappears on eject, and sudo quietly
# falls back to the password.
swift "$HERE/scripts/make-dmg-background.swift" >/dev/null
bash "$HERE/scripts/make-dmg.sh" "$APP" "$DMG"
# Signer le conteneur lui-même, et pas seulement ce qu'il transporte. Sans cela il
# porte bien un ticket de notarisation, mais `spctl -a -t open` le refuse en
# « no usable signature » : rien n'atteste que l'image n'a pas été altérée après coup.
# À faire AVANT la notarisation, sinon le ticket ne correspond plus au fichier signé.
codesign --force --timestamp --sign "$DEV_ID" "$DMG"

# Le paquet contient l'app SIGNÉE ci-dessus : il doit donc être construit après l'étape 2,
# jamais avant. Il porte le chemin d'installation à une seule autorisation ;
# BUILD_PKG=0 le saute.
BUILD_PKG="${BUILD_PKG:-1}"
if [ "$BUILD_PKG" != "0" ]; then
  echo "══ 5  Paquet d'installation ══"
  ALLOW_UNSIGNED_PKG=0 bash "$HERE/scripts/build-pkg.sh" "$APP" "$PKG"
fi

echo "══ 6  Notarisation (upload + attente Apple) ══"
notarize "$DMG"
if [ "$BUILD_PKG" != "0" ]; then
  notarize "$PKG"
fi

echo "══ 7  Staple ══"
# On staple les conteneurs QUI ONT ÉTÉ SOUMIS (pas un rebuild : un conteneur recréé
# après coup n'a pas de ticket chez Apple → 'could not find ticket'). L'app est staplée
# en plus.
# The ticket server is sometimes unreachable for a moment; the notarization itself is done.
staple() {
  local try
  for try in 1 2 3 4 5; do
    xcrun stapler staple "$1" && return 0
    sleep $((try * 5))
  done
  return 1
}
staple "$APP"
staple "$DMG"
if [ "$BUILD_PKG" != "0" ]; then
  staple "$PKG"
fi
for f in "$APP" "$DMG" $( [ "$BUILD_PKG" != "0" ] && echo "$PKG" ); do
  xcrun stapler validate "$f" >/dev/null || { echo "❌ No valid ticket stapled to $f" >&2; exit 1; }
done

echo "══ 8  Vérification Gatekeeper ══"
# Ce que verra quelqu'un qui télécharge : l'app doit être notarisée, l'image et le
# paquet doivent l'être ET porter une signature valide.
spctl -a -vv -t exec "$APP" 2>&1 | head -2
spctl -a -vv -t open --context context:primary-signature "$DMG" 2>&1 | head -2
if [ "$BUILD_PKG" != "0" ]; then
  spctl -a -vv -t install "$PKG" 2>&1 | head -2
  [ "$(git rev-parse HEAD)" = "$BUILD_COMMIT" ] && [ -z "$(git status --porcelain)" ] \
    || { echo 'Source changed during the release build; rebuild from a fixed commit' >&2; exit 1; }
  swift "$HERE/scripts/verify-release.swift" "${MARKETING_VERSION:?Set MARKETING_VERSION}" "${BUILD_VERSION:?Set BUILD_VERSION}" --record
fi

echo
echo "✅ $DMG — notarisé + staplé, prêt pour GitHub Releases."
if [ "$BUILD_PKG" != "0" ]; then
  echo "✅ $PKG — idem, installation en une seule autorisation."
fi
