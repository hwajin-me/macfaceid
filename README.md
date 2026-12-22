<div align="center">

<img src="assets/logo.png" width="88" alt="Mugshot logo" />

# Mugshot

**Webcam-based face recognition for local macOS authentication.**

sudo · administrator dialogs · keychain · lock screen

macOS 14 or later · Apple silicon · [MIT](LICENSE)

<img src="assets/readme/overview.jpg" width="860" alt="Mugshot Overview with recognition testing and shortcuts to Face, macOS Session, and Terminal &amp; Prompts" />

<sub>Mugshot 1.5.0 on macOS. [More screenshots](docs/VISUALS.md)</sub>

</div>

Mugshot can start scanning automatically during supported prompts. If a scan fails or is
cancelled, macOS continues with its usual password or Touch ID options.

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
brew tap hwajin-me/tap
brew trust --cask hwajin-me/tap/mugshot   # asked by Homebrew 7 for taps outside homebrew/*
brew install --cask hwajin-me/tap/mugshot
```

Mugshot checks for new versions by itself (switch in **Overview**). `brew upgrade` works too: both
follow this repository's releases.

Or download and open `Mugshot.pkg` from [GitHub Releases](../../releases).

## Set up

1. Open Mugshot and register your face.
2. Select **Test Recognition** in **Overview**. To test the sudo integration, run
   `sudo -k && sudo true`.
3. To enable lock-screen unlock or password autofill, open **macOS Session** and follow
   the setup sheet. Mugshot checks the login password and stores it in this Mac’s Keychain.

On macOS 27.3, the setup sheet points to **System Settings › Privacy & Security › System & App
Protection Override**. Click **+**, select Mugshot, then choose **Bypass System Protections**.
On earlier versions, use **Accessibility** under **Privacy & Security**.

See the [usage guide](docs/usage.md) for prompt order, lock-screen triggers, and optional
iCloud and Mac-to-Mac features.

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

## Documentation

- [Usage and settings](docs/usage.md)
- [Approval from another Mac](docs/peer-approval.md)
- [Security and privacy](SECURITY.md)
- [Native engine](docs/native-engine.md) and [recognition performance](docs/recognition-performance.md)
- [Contributing](CONTRIBUTING.md), [release process](docs/RELEASE.md), and [changelog](CHANGELOG.md)

## Credits

A fork of [macos-faceid](https://github.com/Lorenzo-Coslado/macos-faceid) by Lorenzo Coslado. Uses the
[YuNet and SFace models](https://github.com/opencv/opencv_zoo) from OpenCV. Independent of Apple.
Code is under the [MIT license](LICENSE); third-party artwork keeps its own rights.
