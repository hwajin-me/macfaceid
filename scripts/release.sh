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
REPO="${RELEASE_REPO:-hwajin-me/macfaceid}"
# Homebrew tap that serves Casks/mugshot.rb (a clone of it, to publish the cask).
TAP="${RELEASE_TAP:-hwajin-me/homebrew-tap}"
# The source checked, the release and the appcast must all be the same repository.
case "$(git remote get-url origin)" in
  *"github.com:$REPO.git" | *"github.com/$REPO.git" | *"github.com:$REPO" | *"github.com/$REPO") ;;
  *) echo "origin is not $REPO: set RELEASE_REPO or fix the remote" >&2; exit 1 ;;
esac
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
swift scripts/release-check.swift monotonic "$BUILD"
STAGE="$HERE/dist/appcast-stage"
# Builds without a Sparkle feed (SUFeedURL) update through Homebrew or the package only.
FEED=false
/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "$HERE/dist/Mugshot.app/Contents/Info.plist" >/dev/null 2>&1 && FEED=true
if [ "$FEED" = true ]; then
  rm -rf "$STAGE"
  mkdir -p "$STAGE"
  cp "$DMG" "$STAGE/"
  "$SPARKLE_BIN/generate_appcast" --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/" "$STAGE"
  # Validate the signature against the public key embedded in the actual app.
  swiftc scripts/verify-update.swift -o dist/verify-update
  swift scripts/release-check.swift appcast "$STAGE/appcast.xml" "$MARKETING" "$BUILD"
fi
# The cask is generated (and checked: Developer ID, stapled, Gatekeeper) for every release.
bash scripts/make-cask.sh "$MARKETING" "$PKG" "$HERE/dist/mugshot.rb"
swift scripts/release-check.swift notes "$MARKETING"
ASSETS=("$DMG" "$PKG" "$HERE/dist/SHA256SUMS" "$HERE/dist/release-manifest.json")
if [ -n "$EXISTING" ]; then
  gh release upload "$TAG" "${ASSETS[@]}" --repo "$REPO" --clobber
  gh release edit "$TAG" --repo "$REPO" --notes-file "$HERE/dist/release-notes.md"
else
  gh release create "$TAG" "${ASSETS[@]}" --repo "$REPO" --target "$COMMIT" --draft \
    --title "Mugshot $MARKETING" --notes-file "$HERE/dist/release-notes.md"
fi
if [ "$PUBLISH" = true ]; then
  gh release edit "$TAG" --repo "$REPO" --draft=false --latest
  if [ "$FEED" = true ]; then
    cp "$STAGE/appcast.xml" appcast.xml
    git add appcast.xml
    git commit -m "Release $MARKETING (build $BUILD): publish verified appcast"
    git push origin HEAD:main
  fi
  # Publish the cask in the tap (Casks/mugshot.rb), from a clean clone of it.
  TAP_DIR="$HERE/dist/tap"
  rm -rf "$TAP_DIR"
  gh repo clone "$TAP" "$TAP_DIR" -- --depth 1
  mkdir -p "$TAP_DIR/Casks"
  cp "$HERE/dist/mugshot.rb" "$TAP_DIR/Casks/mugshot.rb"
  git -C "$TAP_DIR" add Casks/mugshot.rb
  git -C "$TAP_DIR" commit -m "mugshot $MARKETING"
  git -C "$TAP_DIR" push origin HEAD
  TAP_USER="${TAP%%/*}"; TAP_NAME="${TAP#*/homebrew-}"
  echo "Mugshot $MARKETING is public: brew install --cask $TAP_USER/$TAP_NAME/mugshot"
else
  echo "Draft ready. Complete the real installation/lock/uninstall checks before --reuse --publish."
fi
