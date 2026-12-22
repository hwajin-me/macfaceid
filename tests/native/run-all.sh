#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
# Never let a test binary (non-protected install) read or write the real ~/Library faceid data or log.
mkdir -p "$STAGE/home"
export FACEID_TEST_HOME="$STAGE/home"
run() { local name="$1"; shift; swiftc -swift-version 5 -parse-as-library "$@" -o "$STAGE/$name"; "$STAGE/$name"; }
if [[ "${1:-}" == package_setup ]]; then
 run package_setup tests/native/package_setup.swift
 exit
fi
sources=()
while IFS= read -r f; do sources+=("$f"); done < <(find engine -name '*.swift' ! -name main.swift | sort)
bash scripts/build-engine.sh "$STAGE/faceid" "$STAGE/models"
for test in tests/native/*.swift; do
 name="$(basename "$test" .swift)"
 case "$name" in
 package_setup|signing_identity) run "$name" "$test" ;;
 vision_parity)
  swiftc -swift-version 5 -parse-as-library "${sources[@]}" "$test" -o "$STAGE/$name" -framework AVFoundation -framework CoreML -framework CoreVideo -framework Accelerate -framework CryptoKit -framework Security -framework Vision
  "$STAGE/$name" "$STAGE/models" tests/fixtures/native ;;
 *) run "$name" "${sources[@]}" "$test" -framework AVFoundation -framework CoreML -framework CoreVideo -framework Accelerate -framework CryptoKit -framework Security -framework Vision ;;
 esac
done
# Behaviour parity with the former engine (no chooser), and camera/motion checks.
for test in tests/parity/*.swift; do
 name="parity-$(basename "$test" .swift)"
 swiftc -swift-version 5 -parse-as-library "${sources[@]}" "$test" -o "$STAGE/$name" -framework AVFoundation -framework CoreML -framework CoreVideo -framework Accelerate -framework CryptoKit -framework Security -framework Vision
 if [[ "$name" == parity-behavior ]]; then
  "$STAGE/$name"
 else
  "$STAGE/$name"
 fi
done
# Native archive interoperability uses the same CLI and an isolated home.
mkdir -p "$STAGE/archive-home"
swiftc menubar/FaceArchive.swift tests/face_archive.swift -o "$STAGE/face-archive" -framework CryptoKit -framework Security -framework Vision
"$STAGE/face-archive" "$STAGE/faceid" "$STAGE/archive-home"
# Existing CI Swift programs
# (they use top-level entry points)
compile_run() { local name="$1"; shift; swiftc "$@" -o "$STAGE/$name"; "$STAGE/$name"; }
compile_run peer-proof menubar/PeerProof.swift tests/peer_proof.swift
compile_run recognition-policy menubar/RecognitionPolicy.swift menubar/PreferenceSync.swift tests/recognition_policy.swift
compile_run installer-rules installer/PAMConfig.swift installer/AuthorizationRules.swift tests/installer_rules.swift
compile_run seal-entry -parse-as-library installer/SealEntry.swift tests/seal_entry.swift
compile_run guard-health -parse-as-library installer/PAMConfig.swift installer/AuthorizationRules.swift installer/SealEntry.swift installer/Guard.swift installer/SystemInstaller.swift tests/guard_health.swift
mkdir -p "$STAGE/icons"
swift scripts/make-appicon.swift "$STAGE/icons" >/dev/null
swift scripts/make-icon.swift "$STAGE/icons" >/dev/null
swiftc tests/image_tooling.swift -o "$STAGE/image_tooling"
"$STAGE/image_tooling" "$STAGE/icons"
compile_run enrollment-stream menubar/EnrollmentStream.swift tests/enrollment_stream.swift
bash scripts/check-lock-screen-setup.sh
bash scripts/check-legacy-agent-migration.sh
