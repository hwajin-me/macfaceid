#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"
xcrun --find swiftc >/dev/null
bash scripts/build-engine.sh "$HERE/build/faceid/faceid" "$HERE/build/models"
FACEID_MODELS_DIR="$HERE/build/models" "$HERE/build/faceid/faceid" selftest
echo 'Next: bash scripts/build-standalone.sh'
