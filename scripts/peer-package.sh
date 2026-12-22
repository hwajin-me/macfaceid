#!/bin/bash
# Run from the source checkout. No account or signing material is stored in Git.
set -euo pipefail
cd "$(dirname "$0")/.."
export MUGSHOT_PROFILE="${MUGSHOT_PROFILE:?Set MUGSHOT_PROFILE to the downloaded Developer ID .provisionprofile}"
[ -f "$MUGSHOT_PROFILE" ] || { echo 'Download the Developer ID provisioning profile and check MUGSHOT_PROFILE.' >&2; exit 1; }
export MARKETING_VERSION="${MARKETING_VERSION:-1.5.0}" BUILD_VERSION="${BUILD_VERSION:-15000}"
export LOCAL_SIGN_IDENTITY="${LOCAL_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Developer ID Application:/{print $2}')}"
[[ "$LOCAL_SIGN_IDENTITY" =~ ^[A-Fa-f0-9]{40}$ ]] || { echo 'Select one Developer ID Application fingerprint in LOCAL_SIGN_IDENTITY.' >&2; exit 1; }
swift scripts/peer-profile.swift
TEAM="$(security find-identity -v -p codesigning | grep -i "$LOCAL_SIGN_IDENTITY" | sed -nE 's/.*Developer ID Application: .*\(([A-Z0-9]+)\)".*/\1/p')"
[ -n "$TEAM" ] || { echo 'Missing Developer ID Application identity.' >&2; exit 1; }
export MUGSHOT_INSTALLER_IDENTITY="$(security find-identity -v | awk -v team="($TEAM)" '/Developer ID Installer:/ && index($0,team){print $2; exit}')"
[ -n "$MUGSHOT_INSTALLER_IDENTITY" ] || { echo 'Install a Developer ID Installer identity for the same team.' >&2; exit 1; }
if [ "${1:-}" = --check ]; then echo 'Profile and identities ready'; exit; fi
if [ -z "${FACEID_MODELS_DIR:-}" ] && [ -d /Applications/Mugshot.app/Contents/Resources/models ]; then
  export FACEID_MODELS_DIR=/Applications/Mugshot.app/Contents/Resources/models
fi
export ALLOW_UNSIGNED_PKG=0
bash scripts/build-standalone.sh
app="$PWD/dist/Mugshot.app"
pkg="$PWD/dist/Mugshot-peer.pkg"
codesign --verify --deep --strict -R "=identifier \"us.myong.mugshot\" and certificate leaf = H\"$LOCAL_SIGN_IDENTITY\"" "$app"
codesign -d --entitlements - --xml "$app" 2>/dev/null | swift scripts/release-check.swift entitlements
bash scripts/build-pkg.sh "$app" "$pkg"
pkgutil --check-signature "$pkg"
