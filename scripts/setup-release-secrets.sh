#!/usr/bin/env bash
# Stores what the release workflow needs as GitHub Actions secrets of this repository.
# Run it yourself, once. Secret values go to `gh` on stdin, never on a command line.
#
#   bash scripts/setup-release-secrets.sh <folder>
#
# The folder, outside the repository, holds:
#   application.p12         Developer ID Application certificate and key (Keychain Access > Export)
#   installer.p12           Developer ID Installer certificate and key (same)
#   AuthKey_<KEYID>.p8      App Store Connect API key, for notarization
#   mugshot.provisionprofile  Developer ID profile with the CloudKit entitlement
#   sparkle.key             vendor/sparkle/bin/generate_keys -x <folder>/sparkle.key
# Delete the folder afterwards.
set -euo pipefail
umask 077
dir="${1:?usage: setup-release-secrets.sh <folder>}"
repo="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
keys=("$dir"/AuthKey_*.p8)
for file in "$dir/application.p12" "$dir/installer.p12" "${keys[0]}" "$dir/mugshot.provisionprofile" "$dir/sparkle.key"; do
  [ -s "$file" ] || { echo "Missing: $file" >&2; exit 1; }
done
key_id="$(basename "${keys[0]}" .p8)"; key_id="${key_id#AuthKey_}"

read -r -p 'Apple Team ID: ' team
read -r -p 'App Store Connect issuer ID: ' issuer
read -r -s -p 'Password of application.p12: ' application_password; echo
read -r -s -p 'Password of installer.p12: ' installer_password; echo
read -r -s -p 'Token that may run workflows of hwajin-me/homebrew-tap: ' tap; echo

put() { gh secret set "$1" --repo "$repo"; }
printf '%s' "$team" | put APPLE_TEAM_ID
base64 < "$dir/application.p12" | put APPLE_APPLICATION_P12
printf '%s' "$application_password" | put APPLE_APPLICATION_P12_PASSWORD
base64 < "$dir/installer.p12" | put APPLE_INSTALLER_P12
printf '%s' "$installer_password" | put APPLE_INSTALLER_P12_PASSWORD
base64 < "${keys[0]}" | put ASC_PRIVATE_KEY
printf '%s' "$key_id" | put ASC_KEY_ID
printf '%s' "$issuer" | put ASC_ISSUER_ID
(cd "$dir" && zip -q - mugshot.provisionprofile) | base64 | put APPLE_PROFILES_ZIP
base64 < "$dir/sparkle.key" | put APPLE_SPARKLE_PRIVATE_KEY
printf '%s' "$tap" | put TAP_DISPATCH_TOKEN
echo "Stored in $repo. Delete $dir now."
