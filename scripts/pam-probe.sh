#!/usr/bin/env bash
# Prints "consulted" when the sudo PAM stack ran pam_faceid.
#
# Not sudo(8) itself: CI runners grant NOPASSWD, so sudo skips authentication and never reads
# the PAM stack. pam_chain_test drives the same service name directly. The proof is the module's
# own log: without a local terminal (a CI job, SSH) it steps aside before it contacts the engine,
# on purpose. What it answers once it does is covered by tests/native/c_modules.c.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
NAME="pamprobe$$"   # unique, so that only this run's log lines count
clang -Wall -O2 -o "$WORK/$NAME" "$HERE/pam/pam_chain_test.c" -lpam
"$WORK/$NAME" "$(id -un)" </dev/null >&2 || true
for _ in 1 2 3 4 5; do
  if /usr/bin/log show --last 2m --style compact --predicate \
      "process == \"$NAME\" AND subsystem == \"us.myong.mugshot\" AND category == \"pam\"" 2>/dev/null \
      | grep -c 'us.myong.mugshot:pam' >/dev/null; then
    echo consulted
    exit 0
  fi
  sleep 1
done
