#!/usr/bin/env bash
# End-to-end check that sudo actually reaches our PAM module.
#
# Why this exists: 1.0.2 installed everything correctly on macOS 15 and still fell back
# to the password, because /etc/pam.d/sudo did not include sudo_local, so the module was
# never consulted. Everything "looked" installed. Only asking sudo to run and observing
# whether the module was contacted catches that.
#
# scripts/pam-probe.sh explains how that is observed.
#
# Destructive: installs the module system-wide. CI only.
set -euo pipefail

APP="${1:?usage: check-pam-chain.sh /path/to/Mugshot.app}"

echo "== Installing the module the way the privileged helper does =="
sudo "$APP/Contents/MacOS/mugshotctl" install --sudo

echo "== /etc/pam.d/sudo =="
cat /etc/pam.d/sudo

echo "== Running the sudo PAM stack =="
if [ "$(bash "$(dirname "$0")/pam-probe.sh")" != "consulted" ]; then
  echo "FAIL: the sudo PAM stack never consulted pam_faceid." >&2
  echo "      The module is installed but not in sudo's chain (missing include?)." >&2
  exit 1
fi
echo "PASS: the sudo PAM stack consulted pam_faceid"
