#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
# Never let a test binary (non-protected install) read or write the real ~/Library faceid data or log.
mkdir -p "$STAGE/home"
export FACEID_TEST_HOME="$STAGE/home"
# Tests do not depend on each other: a few run at once, each with its own home and log.
JOBS="${TEST_JOBS:-4}"
names=()
job() {
 local name="$1"; shift
 while (( $(jobs -rp | wc -l) >= JOBS )); do sleep 0.1; done
 names+=("$name")
 (
  trap - EXIT
  export FACEID_TEST_HOME="$STAGE/home-$name"
  mkdir -p "$FACEID_TEST_HOME"
  rc=0; ( set -e; "$@" ) >"$STAGE/$name.log" 2>&1 || rc=$?
  echo "$rc" >"$STAGE/$name.rc"
 ) &
}
finish() {
 wait
 local failed=0 name rc
 for name in "${names[@]}"; do
  cat "$STAGE/$name.log"
  rc="$(cat "$STAGE/$name.rc" 2>/dev/null || echo lost)"
  if [[ "$rc" != 0 ]]; then echo "FAILED: $name (exit $rc)" >&2; failed=1; fi
 done
 return "$failed"
}
run() { local name="$1"; shift; swiftc -swift-version 5 -parse-as-library "$@" -o "$STAGE/$name"; "$STAGE/$name"; }
if [[ "${1:-}" == package_setup ]]; then
 run package_setup tests/native/package_setup.swift
 exit
fi
sources=()
while IFS= read -r f; do sources+=("$f"); done < <(find engine -name '*.swift' ! -name main.swift | sort)
frameworks=(-framework AVFoundation -framework CoreML -framework CoreVideo -framework Accelerate -framework CryptoKit -framework Security -framework Vision)
bash scripts/build-engine.sh "$STAGE/faceid" "$STAGE/models"

vision_parity() {
 swiftc -swift-version 5 -parse-as-library "${sources[@]}" tests/native/vision_parity.swift -o "$STAGE/vision_parity" "${frameworks[@]}"
 "$STAGE/vision_parity" "$STAGE/models" tests/fixtures/native
}
# Native archive interoperability uses the same CLI and an isolated home.
face_archive() {
 mkdir -p "$STAGE/archive-home"
 swiftc menubar/FaceArchive.swift tests/face_archive.swift -o "$STAGE/face-archive" -framework CryptoKit -framework Security -framework Vision
 "$STAGE/face-archive" "$STAGE/faceid" "$STAGE/archive-home"
}
icons() {
 mkdir -p "$STAGE/icons"
 swift scripts/make-appicon.swift "$STAGE/icons" >/dev/null
 swift scripts/make-icon.swift "$STAGE/icons" >/dev/null
 swiftc tests/image_tooling.swift -o "$STAGE/image_tooling"
 "$STAGE/image_tooling" "$STAGE/icons"
}
# The PAM module and the authorization plug-in, driven like sudo and authorizationhost do.
c_module() {
 local name="$1"; shift
 clang -O1 -Wall -Wextra -Werror "$@" tests/native/c_modules.c -o "$STAGE/$name"
 "$STAGE/$name"
}
# Programs with top-level entry points.
compile_run() { local name="$1"; shift; swiftc "$@" -o "$STAGE/$name"; "$STAGE/$name"; }

for test in tests/native/*.swift; do
 name="$(basename "$test" .swift)"
 case "$name" in
 package_setup|signing_identity) job "$name" run "$name" "$test" ;;
 vision_parity) job "$name" vision_parity ;;
 *) job "$name" run "$name" "${sources[@]}" "$test" "${frameworks[@]}" ;;
 esac
done
# Behaviour parity with the former engine (no chooser), and camera/motion checks.
for test in tests/parity/*.swift; do
 name="parity-$(basename "$test" .swift)"
 job "$name" run "$name" "${sources[@]}" "$test" "${frameworks[@]}"
done
job face-archive face_archive
job pam-module c_module pam-module -DTEST_PAM -lobjc -framework CoreFoundation -framework Security -framework OpenDirectory -lbsm -lpam
job auth-plugin c_module auth-plugin -framework CoreFoundation -framework Security -framework SystemConfiguration -lbsm
job peer-proof compile_run peer-proof menubar/PeerProof.swift tests/peer_proof.swift
job dialog-signals compile_run dialog-signals menubar/DialogSignals.swift tests/dialog_signals/main.swift
job history-sync compile_run history-sync menubar/FaceArchive.swift menubar/HistorySync.swift tests/history_sync.swift
job recognition-policy compile_run recognition-policy menubar/RecognitionPolicy.swift helpers/HUDText.swift menubar/PreferenceSync.swift tests/recognition_policy.swift
job feature-policy compile_run feature-policy -parse-as-library menubar/FeaturePolicy.swift tests/feature_policy.swift
job settings-policy compile_run settings-policy -parse-as-library menubar/SettingsPolicy.swift tests/settings_policy.swift
job notch-haptics compile_run notch-haptics -parse-as-library menubar/NotchHaptics.swift tests/notch_haptics.swift
job installer-rules compile_run installer-rules -D INSTALLER_TRANSACTION_TESTS installer/PAMConfig.swift installer/AuthorizationRules.swift installer/SealEntry.swift engine/Core/SealLimits.swift installer/Guard.swift installer/SystemInstaller.swift tests/installer_rules.swift
job uninstall-recovery compile_run uninstall-recovery installer/FullUninstaller.swift tests/uninstall_recovery.swift
job seal-entry compile_run seal-entry -parse-as-library installer/SealEntry.swift engine/Core/SealLimits.swift tests/seal_entry.swift
job guard-health compile_run guard-health -parse-as-library installer/PAMConfig.swift installer/AuthorizationRules.swift installer/SealEntry.swift engine/Core/SealLimits.swift installer/Guard.swift installer/SystemInstaller.swift tests/guard_health.swift
job failure-store compile_run failure-store -parse-as-library installer/PAMConfig.swift installer/AuthorizationRules.swift installer/SealEntry.swift engine/Core/SealLimits.swift engine/Core/FailureLimit.swift installer/Guard.swift installer/SystemInstaller.swift helpertool/FailureStore.swift tests/failure_store.swift
job enrollment-stream compile_run enrollment-stream menubar/EnrollmentStream.swift tests/enrollment_stream.swift
# The token extension: compiles as an extension; its certificate; no key without the entitlement.
face_token() {
 swiftc -swift-version 5 -parse-as-library -module-name MugshotToken ctktoken/TokenKey.swift ctktoken/extension/*.swift menubar/EngineRequest.swift engine/Core/EngineLocation.swift -framework CryptoTokenKit -Xlinker -e -Xlinker _NSExtensionMain -o "$STAGE/MugshotToken"
 swiftc -swift-version 5 -parse-as-library ctktoken/host/FaceToken.swift ctktoken/TokenKey.swift tests/face_token.swift -framework CryptoTokenKit -framework Security -o "$STAGE/face-token"
 "$STAGE/face-token"
}
job face-token face_token
job token-pairing compile_run token-pairing -parse-as-library installer/TokenIdentity.swift tests/token_identity.swift
job icons icons
job lock-screen-setup bash scripts/check-lock-screen-setup.sh
job legacy-agent-migration bash scripts/check-legacy-agent-migration.sh
finish
