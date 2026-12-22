#!/bin/bash
# Explicitly run after reviewing the signed peer package. This uploads it to Apple.
set -euo pipefail
cd "$(dirname "$0")/.."
pkg="$PWD/dist/Mugshot-peer.pkg"
profile="${NOTARY_PROFILE:-mugshot-notary}"
[ -f "$pkg" ] || { echo 'Run scripts/peer-package.sh first.' >&2; exit 1; }
pkgutil --check-signature "$pkg"
result="$(mktemp -t mugshot-notary)"
trap 'rm -f "$result"' EXIT
xcrun notarytool submit "$pkg" --keychain-profile "$profile" --wait --output-format json >"$result"
swift scripts/release-check.swift notary "$result"
xcrun stapler staple "$pkg"
xcrun stapler validate "$pkg"
spctl --assess --type install --verbose=2 "$pkg"
