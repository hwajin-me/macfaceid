#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/scripts/macos-target.sh"
if [[ $# -lt 1 || $# -gt 2 ]]; then echo "usage: $0 <out-binary> [<models-out-dir>]" >&2; exit 2; fi
out="$1"
if [[ $# == 2 ]]; then
    mkdir -p "$2"
    xcrun coremlc compile "$ROOT/models/coreml/YuNet.mlpackage" "$2"
    xcrun coremlc compile "$ROOT/models/coreml/SFace.mlpackage" "$2"
fi
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(find "$ROOT/engine" -type f -name '*.swift' | sort)
tmp=""
trap 'if [[ -n "$tmp" ]]; then rm -rf "$tmp"; fi' EXIT
if [[ ! -f "$ROOT/engine/main.swift" ]]; then
    tmp="$(mktemp -d)"
    echo 'import Foundation' > "$tmp/main.swift"
    sources+=("$tmp/main.swift")
fi
mkdir -p "$(dirname "$out")"
xcrun swiftc -O -swift-version 5 -target "$MUGSHOT_SWIFT_TARGET" "${sources[@]}" -o "$out" \
    -framework Foundation -framework AVFoundation -framework CoreML -framework CoreVideo \
    -framework Accelerate -framework CryptoKit -framework Security -framework Vision
