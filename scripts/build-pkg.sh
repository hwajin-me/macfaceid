#!/usr/bin/env bash
# Construit Mugshot.pkg — le chemin d'installation à une seule autorisation.
#
# Pourquoi un paquet plutôt qu'une image disque : brancher Face ID sur `sudo` demande
# d'écrire dans /etc/pam.d, que macOS protège. Une app ne peut y arriver qu'en faisant
# accorder à la main deux autorisations distinctes (Éléments d'ouverture pour le daemon
# privilégié, puis Accès complet au disque). L'Installeur système, lui, s'exécute déjà
# en root avec ce droit : un seul mot de passe suffit, et il pose l'app au bon endroit
# au passage — donc plus de glisser-déposer ni d'app lancée depuis l'image disque.
#
# Usage : build-pkg.sh <App.app> <out.pkg>
#
# Signature : réclame un certificat « Developer ID Installer » (distinct du « Developer
# ID Application » qui signe l'app). Sans lui, la construction est refusée. Pour les
# tests locaux uniquement, ALLOW_UNSIGNED_PKG=1 permet un paquet non signé.
# MUGSHOT_STAGE_FOR_PRODUCTSIGN=1 keeps distribution checks and version rules.
# It writes only a .unsigned.pkg intermediate for a separate productsign invocation.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:?usage: build-pkg.sh <App.app> <out.pkg>}"
OUT="${2:?usage: build-pkg.sh <App.app> <out.pkg>}"
STAGE_SIGNING="${MUGSHOT_STAGE_FOR_PRODUCTSIGN:-0}"
if [[ "$STAGE_SIGNING" == 1 && ( "$OUT" != *.unsigned.pkg || "${ALLOW_UNSIGNED_PKG:-0}" == 1 ) ]]; then
  echo "Deferred signing requires a .unsigned.pkg path and distribution checks." >&2
  exit 1
fi
PKGDIR="$HERE/packaging/pkg"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
           "$APP/Contents/Info.plist" 2>/dev/null || echo 1.0)"

[ -d "$APP" ] || { echo "app introuvable : $APP" >&2; exit 1; }
[ "$(basename "$APP")" = "Mugshot.app" ] || { echo "le bundle doit s'appeler Mugshot.app" >&2; exit 1; }
codesign --verify --deep --strict "$APP"
# Ad-hoc signatures identify a single build by its hash. TCC grants then become stale
# after an update even though System Settings can still show the old entry as checked.
# Only allow such packages explicitly for local tests, never silently for distribution.
if [ "${ALLOW_UNSIGNED_PKG:-0}" != "1" ]; then
  codesign --verify --strict -R '=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$APP" \
    || { echo "Distribution requires a Developer ID Application signature (local tests: ALLOW_UNSIGNED_PKG=1)." >&2; exit 1; }
fi
# A local package stays unsigned unless an identity is named: productbuild waits without a word
# on a keychain dialog nobody may be there to answer.
IDENTITY=""
if [ "$STAGE_SIGNING" != 1 ] && [ "${ALLOW_UNSIGNED_PKG:-0}" != "1" ]; then
  IDENTITY="$(security find-identity -v 2>/dev/null \
              | sed -n 's/.*"\(Developer ID Installer: [^"]*\)".*/\1/p' | head -1)"
fi
if [ -n "${MUGSHOT_INSTALLER_IDENTITY:-}" ]; then
  IDENTITY="$MUGSHOT_INSTALLER_IDENTITY"
fi
if [ "$STAGE_SIGNING" != 1 ] && [ -z "$IDENTITY" ] && [ "${ALLOW_UNSIGNED_PKG:-0}" != "1" ]; then
  echo "Distribution requires a Developer ID Installer certificate (local tests: ALLOW_UNSIGNED_PKG=1)." >&2
  exit 1
fi
RESOURCES="$APP/Contents/Resources"
CTL="$APP/Contents/MacOS/mugshotctl"
for asset in "$RESOURCES/pam/pam_faceid.so" "$CTL" \
             "$RESOURCES/authorization/MugshotAuth.bundle/Contents/MacOS/MugshotAuth"; do
  [ -f "$asset" ] && [ ! -L "$asset" ] \
    || { echo "Missing or linked helper asset: $asset" >&2; exit 1; }
done
# Every installer step is the signed mugshotctl binary; no shell script is packaged.
codesign --verify --strict "$CTL"

STAGE="$(mktemp -d)"
COMPONENTS="$(mktemp -d)"
SCRIPTS="$(mktemp -d)"
trap 'rm -rf "$STAGE" "$COMPONENTS" "$SCRIPTS"' EXIT

echo "== Composant 1/2 : l'app =="
mkdir -p "$STAGE/Applications"
# ditto plutôt que cp -R : il ne traîne ni drapeau de quarantaine ni fork de ressource
# dans l'étape de préparation. (Les entrées « ._xxx » qu'on voit ensuite dans le BOM du
# paquet sont normales : pkgbuild les génère pour chaque chemin, même depuis une racine
# sans le moindre attribut étendu — c'est son encodage des métadonnées.)
ditto --norsrc --noextattr --noqtn "$APP" "$STAGE/Applications/$(basename "$APP")"
swift "$HERE/scripts/bundle-permissions.swift" "$STAGE/Applications/$(basename "$APP")"

# Désactiver la RELOCALISATION, sinon l'installeur n'installe pas où on lui dit.
#
# macOS cherche, via Spotlight, un bundle portant déjà le même identifiant, et installe
# À CET ENDROIT plutôt que dans /Applications. Sur une machine de développement, il
# trouvait dist/Mugshot.app et y déversait le paquet :
#
#   PackageKit: Applications/Mugshot.app relocated to Users/…/dist/Mugshot.app
#
# L'utilisateur ne trouvait alors rien dans Applications, et le script postinstall,
# qui cherche l'app à son emplacement normal, échouait dans la foulée. `relocatable=false`
# sur le paquet ne suffit pas : c'est par bundle que ça se règle, via un component plist.
COMPONENT="$COMPONENTS/component.plist"
pkgbuild --analyze --root "$STAGE" "$COMPONENT" >/dev/null
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$COMPONENT" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :0:BundleIsRelocatable bool false" "$COMPONENT"
# Local test bundles often reuse/default to a lower version than the installed
# release. Explicit local installation must actually replace that older binary.
if [ "${ALLOW_UNSIGNED_PKG:-0}" = "1" ]; then
  /usr/libexec/PlistBuddy -c "Set :0:BundleIsVersionChecked false" "$COMPONENT"
fi

install -m 755 "$CTL" "$SCRIPTS/postinstall"
install -m 755 "$CTL" "$SCRIPTS/preinstall"
printf 'app\n' > "$SCRIPTS/component"
/usr/bin/shasum -a 256 "$APP/Contents/MacOS/Mugshot" | /usr/bin/awk '{print $1}' > "$SCRIPTS/expected-app-sha256"
pkgbuild --root "$STAGE" \
         --component-plist "$COMPONENT" \
         --scripts "$SCRIPTS" \
         --identifier us.myong.mugshot.app \
         --version "$VERSION" \
         --install-location / \
         "$COMPONENTS/app.pkg" >/dev/null

echo "== Composant 2/2 : sudo, écran verrouillé et invites administrateur =="
# Installer extracts these private resources only for the selected component.
# postinstall is mugshotctl: it installs the PAM module and the authorization plugin
# from this directory, after checking the plugin is signed by the same certificate.
HELPER="$COMPONENTS/helper-scripts"
mkdir -p "$HELPER/pam" "$HELPER/authorization"
install -m 755 "$CTL" "$HELPER/postinstall"
printf 'system\n' > "$HELPER/component"
install -m 755 "$RESOURCES/pam/pam_faceid.so" "$HELPER/pam/"
ditto --norsrc --noextattr --noqtn "$RESOURCES/authorization/MugshotAuth.bundle" \
      "$HELPER/authorization/MugshotAuth.bundle"
pkgbuild --nopayload \
         --install-location / \
         --identifier us.myong.mugshot.sudo \
         --version "$VERSION" \
         --scripts "$HELPER" \
         "$COMPONENTS/sudo.pkg" >/dev/null
rm -rf "$HELPER"

echo "== Assemblage =="
cp "$PKGDIR/welcome.html" "$PKGDIR/conclusion.html" "$COMPONENTS/"
SIGN=()
if [ "$STAGE_SIGNING" = 1 ]; then
  echo "Preparing unsigned intermediate for productsign. Do not install."
elif [ -n "$IDENTITY" ]; then
  echo "   signé par : $IDENTITY"
  SIGN=(--sign "$IDENTITY")
else
  echo "   ⚠️  aucun certificat « Developer ID Installer » : paquet NON signé." >&2
  echo "      Utilisable pour tester ici, refusé par Gatekeeper ailleurs." >&2
  echo "      À créer sur developer.apple.com (même équipe que le certificat app)." >&2
fi

BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")"
case "$BUILD_NUMBER" in ''|*[!0-9]*) echo "CFBundleVersion must be an integer: $BUILD_NUMBER" >&2; exit 1;; esac
sed "s/__MUGSHOT_BUILD__/$BUILD_NUMBER/" "$PKGDIR/distribution.xml" > "$COMPONENTS/distribution.xml"

# Preserve any previously verified product if productbuild or signing fails.
productbuild --distribution "$COMPONENTS/distribution.xml" \
             --package-path "$COMPONENTS" \
             --resources "$COMPONENTS" \
             "${SIGN[@]+"${SIGN[@]}"}" \
             "$COMPONENTS/product.pkg" >/dev/null
if [ "${#SIGN[@]}" -gt 0 ]; then
  pkgutil --check-signature "$COMPONENTS/product.pkg" >/dev/null
fi
mv -f "$COMPONENTS/product.pkg" "$OUT"
if [ "$STAGE_SIGNING" = 1 ]; then
  echo "Pending Developer ID Installer signature: $OUT"
  exit 0
fi

echo
echo "✅ $OUT  ($(du -h "$OUT" | cut -f1))"
echo "   Vérifier le contenu :  pkgutil --expand \"$OUT\" /tmp/mugshot-pkg && ls -R /tmp/mugshot-pkg"
