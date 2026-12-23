#!/usr/bin/env bash
# Prepare a verified GitHub draft; --publish is the final public release step.
# Usage: release.sh <version> <build> [--reuse] [--publish]
# --reuse resumes from existing notarized artifacts and their verification manifest.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$HERE"
MARKETING="${1:?usage: release.sh <version> <build> [--reuse] [--publish]}"
BUILD="${2:?usage: release.sh <version> <build> [--reuse] [--publish]}"
shift 2
REUSE=false
PUBLISH=false
for option in "$@"; do
  case "$option" in
    --reuse) REUSE=true ;;
    --publish) PUBLISH=true ;;
    *) echo "Unknown release option: $option" >&2; exit 1 ;;
  esac
done
[[ "$MARKETING" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'Expected a numeric semantic version' >&2; exit 1; }
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || { echo 'Expected a positive build number' >&2; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo 'Commit all release sources before building or publishing' >&2; exit 1; }
# GitHub resolves the previous origin name after a rename. Use the current name for
# the release, the cask URL and the update feed embedded in the app.
ORIGIN="$(git remote get-url origin)"
ORIGIN="${ORIGIN%.git}"
case "$ORIGIN" in
  https://github.com/*) ORIGIN_REPO="${ORIGIN#https://github.com/}" ;;
  git@github.com:*) ORIGIN_REPO="${ORIGIN#git@github.com:}" ;;
  ssh://git@github.com/*) ORIGIN_REPO="${ORIGIN#ssh://git@github.com/}" ;;
  *) echo 'origin must point to a GitHub repository' >&2; exit 1 ;;
esac
[[ "$ORIGIN_REPO" =~ ^[[:alnum:]_.-]+/[[:alnum:]_.-]+$ ]] || { echo 'Invalid GitHub origin' >&2; exit 1; }
REPO="$(gh api "repos/$ORIGIN_REPO" --jq .full_name)"
[[ "$REPO" =~ ^[[:alnum:]_.-]+/[[:alnum:]_.-]+$ ]] || { echo 'Could not resolve GitHub origin' >&2; exit 1; }
[[ "${RELEASE_REPO:-$REPO}" == "$REPO" ]] || { echo "RELEASE_REPO must match the current origin name: $REPO" >&2; exit 1; }
export RELEASE_REPO="$REPO"
TAG="v$MARKETING"
COMMIT="$(git rev-parse HEAD)"
DMG="$HERE/dist/Mugshot.dmg"
PKG="$HERE/dist/Mugshot.pkg"
SPARKLE_BIN="$HERE/vendor/sparkle/bin"
# A successful historical run on another tree is not evidence for this release.
CI="$(gh run list --repo "$REPO" --workflow ci.yml --commit "$COMMIT" --limit 10 --json status,conclusion)"
swift scripts/release-check.swift ci <<< "$CI"
if [ "$PUBLISH" = true ]; then
  REMOTE="$(git ls-remote origin refs/heads/main | awk '{print $1}')"
  [ "$REMOTE" = "$COMMIT" ] || { echo 'Publish the reviewed source commit to main first' >&2; exit 1; }
fi
# Refuse to overwrite an already public release.
EXISTING="$(gh release view "$TAG" --repo "$REPO" --json isDraft,targetCommitish 2>/dev/null || true)"
if [ -n "$EXISTING" ]; then
  swift scripts/release-check.swift draft "$COMMIT" <<< "$EXISTING"
fi
if [ "$REUSE" = false ]; then
  export MARKETING_VERSION="$MARKETING" BUILD_VERSION="$BUILD"
  bash scripts/build-release.sh
fi
swift scripts/verify-release.swift "$MARKETING" "$BUILD"
# Updating must be monotonic; never offer a lower Sparkle build to existing users.
LIVE="$HERE/dist/live-appcast.xml"
rm -f "$LIVE"
gh release download --repo "$REPO" --pattern appcast.xml --output "$LIVE" 2>/dev/null \
  || [ "$(gh release list --repo "$REPO" --exclude-drafts --json tagName --jq length)" = 0 ] \
  || { echo 'Could not read the feed of the latest release' >&2; exit 1; }
swift scripts/release-check.swift monotonic "$BUILD" "$LIVE"
STAGE="$HERE/dist/appcast-stage"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp "$DMG" "$STAGE/"
"$SPARKLE_BIN/generate_appcast" --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/" -o "$STAGE/appcast.xml" "$STAGE"
# Validate the signature against the public key embedded in the actual app.
swiftc scripts/verify-update.swift -o dist/verify-update
swift scripts/release-check.swift appcast "$STAGE/appcast.xml" "$MARKETING" "$BUILD"
# The cask is generated (and checked: Developer ID, stapled, Gatekeeper) for every release.
bash scripts/make-cask.sh "$MARKETING" "$PKG" "$HERE/dist/mugshot.rb"
swift scripts/release-check.swift notes "$MARKETING"
ASSETS=("$DMG" "$PKG" "$HERE/dist/SHA256SUMS" "$HERE/dist/release-manifest.json"
        "$STAGE/appcast.xml")
if [ -n "$EXISTING" ]; then
  gh release upload "$TAG" "${ASSETS[@]}" --repo "$REPO" --clobber
  gh release edit "$TAG" --repo "$REPO" --notes-file "$HERE/dist/release-notes.md"
else
  gh release create "$TAG" "${ASSETS[@]}" --repo "$REPO" --target "$COMMIT" --draft \
    --title "Mugshot $MARKETING" --notes-file "$HERE/dist/release-notes.md"
fi
if [ "$PUBLISH" = true ]; then
  gh release edit "$TAG" --repo "$REPO" --draft=false --latest
  echo "Legacy Sparkle release published. Publishing central distribution…"
  gh release create "mugshot-v$MARKETING" "$DMG" "$PKG" "$STAGE/appcast.xml" \
    --repo hwajin-me/homebrew-tap --title "Mugshot $MARKETING" --latest=false \
    --notes-file "$HERE/dist/release-notes.md"
else
  echo "Draft ready. Complete the real installation/lock/uninstall checks before --reuse --publish."
fi
