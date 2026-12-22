<div align="center">

<img src="assets/logo.png" width="88" alt="Mugshot logo" />

# Mugshot

**Your face instead of the password or Touch ID, wherever macOS asks for one.**

sudo · administrator dialogs · keychain · lock screen

macOS 14 or later · Apple silicon · [MIT](LICENSE)

<img src="assets/readme/fusion-sudo.gif" width="960" alt="Fusion animation: the camera notch expands, scans a face and confirms recognition for sudo" />

<sub>Illustration. [Sources and wallpaper credit](docs/VISUALS.md)</sub>

</div>

Mugshot replaces an authentication, it never adds one. There is no chooser: the scan starts by
itself, and any miss, cancel or failure leaves macOS with its own prompt. If macOS already accepts
your last Touch ID or password, nothing is scanned.

> [!IMPORTANT]
> Mugshot uses an ordinary 2D webcam, which a photo or a video can fool. It is a convenience, not
> Apple's Face ID. Read the [threat model](SECURITY.md) before you enable it.

## What it covers

| Where | How |
| --- | --- |
| `sudo` in any local terminal | PAM module, next to the password prompt |
| Administrator dialogs | Authorization plug-in, or the dialog is filled for you |
| Keychain and other Apple password dialogs | The stored login password is typed on a match |
| Lock screen of an open session | The stored login password is typed on a match |
| Apple's own sudo and admin prompts (optional) | Smart card (CryptoTokenKit), off by default |

Not covered: FileVault, the first login after a restart, SSH, browsers and third-party password fields.
A Touch ID sheet that macOS shows by itself cannot be answered by another app.

## Install

```bash
brew install --cask hwajin-me/tap/mugshot
```

Or open `Mugshot.pkg` from this repository's [Releases](../../releases). No script is involved: the
package runs the signed `mugshotctl` binary.

## Set up

1. Register your face when the app opens.
2. Try it: `sudo -k && sudo true`.
3. For dialogs and the lock screen, open **Settings › macOS Session**, allow Accessibility and enter
   your login password. It is kept in this Mac's keychain.

**macOS 27.3 and later** calls that permission **System & App Protection Override**. Click **+**,
choose Mugshot, then **Bypass System Protections**. macOS may not show a prompt for it.

## Settings

- **Terminal & Prompts**: whether Face ID comes together with, before or after the other prompts.
- **Security**: waiting times, pause after failed scans, confirmation with Return, smart-card limits.
- **Recognition**: strictness, camera, liveness.
- **Access Conditions**: only on a given Wi-Fi, at a place, or with your iPhone nearby.
- **iCloud & Macs**: preference sync, encrypted face sync, approval from a second Mac.

All of it is described in [docs/usage.md](docs/usage.md).

## If something breaks

Touch ID and the password never depend on Mugshot. If the engine, the app or the plug-in stops,
macOS shows its own prompt.

- **Mugshot is not in the Accessibility list**: click **+** and add it from Applications. Remove an
  old Mugshot entry with **−** first; an entry of an older build does not apply to a new one.
- **sudo still asks for a password**: check **Settings › Terminal & Prompts**, or run
  `/Applications/Mugshot.app/Contents/MacOS/mugshotctl status`.

## Uninstall

Click **Uninstall Mugshot…** in the app. From Terminal:

```bash
M=/Applications/Mugshot.app/Contents/MacOS/mugshotctl
sudo $M uninstall                      # system parts only
sudo $M uninstall --all                # and the app, helper and stored password
sudo $M uninstall --all --delete-data  # and your faces and preferences
```

The original macOS rules come back first. Moving the app to the Trash alone leaves the system parts
behind.

## Build from source

```bash
bash scripts/setup.sh
export LOCAL_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
bash scripts/build-standalone.sh
ALLOW_UNSIGNED_PKG=1 bash scripts/build-pkg.sh dist/Mugshot.app dist/Mugshot.pkg
open dist/Mugshot.pkg
bash tests/native/run-all.sh
```

Keep the same signing identity between builds, or macOS forgets the permissions. More in
[CONTRIBUTING.md](CONTRIBUTING.md), the [engine notes](docs/native-engine.md) and the
[release procedure](docs/RELEASE.md).

## Credits

A fork of [macos-faceid](https://github.com/Lorenzo-Coslado/macos-faceid) by Lorenzo Coslado. Uses the
[YuNet and SFace models](https://github.com/opencv/opencv_zoo) from OpenCV. Independent of Apple.
Code is under the [MIT license](LICENSE); third-party artwork keeps its own rights.
