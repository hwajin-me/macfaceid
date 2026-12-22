# Release procedure

Public releases are Developer ID signed and notarized. The local development
certificate is deliberately not a distribution identity. Keep its keychain;
development rebuilds still use it. The release build explicitly allows a one-time
migration from that pinned local identity to Developer ID. Other identity changes
remain blocked.

## Prepare the source

Commit the release changes, update `CHANGELOG.md`, and choose a marketing version
and a strictly increasing Sparkle build. Push the commit and wait for CI on that
exact commit, including the macOS 15 and 26 bundle jobs. GitHub retired its macOS 14
runners on November 2, 2026. CI still checks every bundled Mach-O against the macOS
14.0 deployment target; validate the candidate on a real macOS 14 Mac before release.

The candidate must include a Developer ID-signed, notarized package and disk image,
SHA-256 checksums, and a provenance manifest binding the artifacts to the reviewed source commit.
Verify the app inside the disk image and the installer payload. Confirm the installed code
resources remain readable when root owns the app bundle.

## Validate on a real Mac

Automated checks do not establish that camera access and keyboard delivery work
on a real locked session. Use the exact candidate package, without resigning it:

1. Install from the package using the native macOS Installer. Confirm the installed
   version and run `codesign --verify --deep --strict /Applications/Mugshot.app`
   as the ordinary logged-in user.
2. Enroll a face, approve camera and Accessibility once, and enable the optional
   lock-screen feature. Enter the login password only in Mugshot.
3. Test `sudo -k && sudo true`, cancellation and the normal password fallback.
4. Lock an existing session and test recognition, a failed match, and wake from
   sleep. Test concurrent Touch ID/password unlocking: the saved password must
   never reach another application.
5. Revoke Accessibility and confirm that no password is typed. Re-enable it and
   check that setup recovers without repeated prompts.
6. Upgrade from the previous public release and a local build. Only an incompatible
   identity migration should require new consent; compatible updates should retain it.
   Run `bash scripts/check-legacy-agent-migration.sh --integration` to validate
   retirement of a real, isolated KeepAlive job. After upgrading an old development
   installation, confirm `com.lorenzo.faceid` is disabled and the socket belongs to
   the engine inside `/Applications/Mugshot.app`.
7. Test uninstallation and verify that sudo and system Touch ID still work. A clean
   user or second Mac is needed to validate first-install behavior independently of
   the developer's existing TCC and Keychain state.

## Prepare and publish

Once the exact source commit has successful CI, prepare the GitHub draft from the
existing verified artifacts in `dist/`. Substitute the chosen marketing version and Sparkle build number:

```bash
bash scripts/release.sh VERSION BUILD --reuse
```

The draft includes the package, disk image, SHA-256 checksums, provenance manifest,
`appcast.xml` (the Sparkle feed), `mugshot.rb` (the Homebrew cask) and changelog. Nobody
receives it yet: the app and the tap only read the latest public release. The script
verifies the update signature against the public key in the actual app before uploading.

After the real-Mac validation, place the reviewed source commit on `main`, then:

```bash
bash scripts/release.sh VERSION BUILD --reuse --publish
```

Publication requires a clean checkout and the exact source commit on remote `main`.
It publishes the release; installed apps then find `appcast.xml` at
`releases/latest/download/`, and the script starts the tap's workflow.
Never replace artifacts in an existing public release. Ship a new version instead.

## Automatic updates

Release builds carry `SUFeedURL` and `SUPublicEDKey` (`MUGSHOT_UPDATES=1`, set by
`scripts/build-release.sh`); local builds have neither and never update themselves. The
private EdDSA key is in the login keychain of the release Mac, account `ed25519`. Keep a
backup outside the repository: `vendor/sparkle/bin/generate_keys -x FILE` exports it, `-f FILE`
imports it. Without it, installed apps refuse every further update.

macOS asks for an administrator when the update replaces the app. If the PAM module or the
plug-in changed, the app then offers to update the system components.

## Homebrew

`scripts/make-cask.sh` writes `dist/mugshot.rb` and refuses a package that is not Developer ID
Installer signed, stapled and accepted by Gatekeeper. The cask is attached to the release. The
`update-cask` workflow of the tap (`RELEASE_TAP`, default `hwajin-me/homebrew-tap`) copies it
from the latest release, after checking its version and checksum. It runs when a release is
published with the script, and every hour.

Releases go to `RELEASE_REPO` (default `hwajin-me/macfaceid`); its CI must have passed on
the exact commit.
