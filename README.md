[English](README.md) · [한국어](README.ko.md) · [日本語](README.ja.md)

<div align="center">
  <img src=".github/assets/logo.png" width="104" alt="Mugshot app icon">
  <h1>Mugshot</h1>
  <p>Use your Mac’s camera to authenticate local macOS prompts and unlock an open session.</p>
  <p>macOS 14 or later · Apple silicon · <a href="../../releases">Download</a></p>
  <img src=".github/assets/screenshots/overview.png" width="860" alt="Mugshot Overview with recognition test and setup shortcuts">
</div>

## Install and set up

Download and open `Mugshot.pkg` from [GitHub Releases](https://github.com/hwajin-me/homebrew-tap/releases?q=mugshot-v), or install with Homebrew.

```sh
brew tap hwajin-me/tap
brew install --cask hwajin-me/tap/mugshot
```

If Homebrew asks you to trust the tap, run `brew trust --cask hwajin-me/tap/mugshot`.
Mugshot can check for updates from **Overview**.

1. Open Mugshot, allow camera access, and enroll your face in **Face**.
2. Select **Test Recognition** in **Overview**.
3. Open **Terminal · sudo** and **Password Prompts** to configure local sudo and administrator prompts. Run `sudo -k && sudo true` to test sudo.
4. Open **macOS Session** to set up lock-screen unlock or password autofill. Follow the permission checklist and enter your Mac login password in Mugshot.

On macOS 27.3, the setup sheet directs you to **System Settings › Privacy & Security › System & App Protection Override**. Add Mugshot and select **Bypass System Protections**. Earlier versions use **Accessibility** under **Privacy & Security**.

## Authentication

| Where | What Mugshot does |
| --- | --- |
| Local terminal sudo | Runs face recognition through PAM. **Terminal · sudo** controls the order relative to Touch ID and password entry. |
| Administrator dialogs | Uses the Authorization plug-in or fills supported dialogs with the saved login password, depending on prompt order and permissions. |
| Trackpad patterns (Beta) | Under **Patterns**, hold four or five fingers in your own shape, or draw a path over nine points with one finger. Either can answer sudo, administrator and system password dialogs instead of your face, with a live picture below the notch. Unlocking the Mac with them is a separate switch. Others can watch and copy a pattern, so everything is off by default, and none ever opens a keychain or signs with the smart card. |
| Supported Apple password dialogs | Fills a focused, empty password field after a match. Keychain dialogs require the matching keychain password. |
| Lock screen | Unlocks an existing session using the login password saved in this Mac’s Keychain. **macOS Session** controls the lock-screen button, display, and recognition triggers. |
| Optional smart card | Adds a CryptoTokenKit integration for supported macOS authentication prompts. Pair it in Mugshot. Face ID and Touch ID run together by default, even with a paired token. |

**Terminal · sudo → Run pam_reattach before Mugshot** is off by default and applies to this Mac. For Touch ID in tmux, an administrator can move Mugshot just after an existing `auth optional pam_reattach.so` rule if it is the first non-Mugshot rule in `sudo_local`. Absolute paths and options such as `ignore_ssh` are preserved. Without a matching rule, the preference is saved for the next installation or toggle. Mugshot does not install pam_reattach. If sudo has no Touch ID rule, add it with **Diagnostics → Touch ID for sudo → Install**. **Diagnostics** also checks every feature and reinstalls the installed parts, one by one or all together.

For a System keychain prompt with both administrator fields, enable simultaneous administrator prompts and keychain autofill in **Password Prompts**. Optional refocusing returns to the verified dialog after a match. Check the requesting app and select **Allow** yourself.

FileVault, first login after restart, SSH sudo, browsers, and third-party password fields are outside the supported scope. macOS password entry and available Touch ID remain fallback options.

## Settings

- **Camera** lets each Mac select a primary and backup camera. Standby rules keep the last camera ready after a scan. Match a saved place, Mac, camera name or device, and power state. All conditions within one rule must match. Any matching rule is enough. Idle frames are discarded.
- **Security** includes optional quick recognition after a successful scan. It requires three fresh matching frames within the configured window. Security also controls the head-turn challenge, attention checks, and pauses after failed recognition.
- **Access Conditions** lets you limit recognition to configured environments. Missing required readings pause recognition.
- **Notch & Motion** offers icon styles, animation speed, state-specific labels and messages, and a preview.
- **iCloud** contains optional encrypted iCloud face and profile backups. Camera and display choices are restored only for the Mac that saved them. Where peer approval is available, the other Mac requires local approval and the requesting Mac uses its own locally stored password.

## Notch and HUD

Open **Notch & Motion** and choose an icon, display size, animation style, and speed. Select **Preview** to see changes without starting authentication. In **Border & Glow**, choose separate border and glow colors and adjust glow spread and brightness. In **Password Prompts**, the optional refocus setting can return to a verified administrator dialog after a click elsewhere. Customize the title and message for each recognition state, including success, failure, lighting, and requests to look at the camera or turn your head.

**Haptic feedback on the notch** gives a light tap on a Force Touch trackpad when the pointer moves over the notch, and over the Mugshot control on the lock screen when the HUD is enabled. It is on by default.

| Success | Lighting guidance | Recognition failure |
| --- | --- | --- |
| ![Success HUD](.github/assets/screenshots/notch-success.png) | ![Lighting HUD](.github/assets/screenshots/notch-warning.png) | ![Failure HUD](.github/assets/screenshots/notch-error.png) |

## Setup guide

Search settings in the sidebar. With launch at login enabled, Mugshot starts quietly. Use the menu bar or reopen the app to show settings. **General** contains launch at login, Dock and menu bar visibility, and menu bar icon. **Updates** lets you check manually or enable automatic checks and installation.

| Goal | Where to configure it |
| --- | --- |
| Select a camera | In **Face**, choose a primary camera and an optional backup. The backup is tried when the primary cannot start or deliver a first frame. Use **General** to set when the camera stays on. Charging excludes a full battery on AC power. |
| Configure recognition | In **Face › Security**, choose head-turn, attention, blink, and gaze checks. Quick recognition requires three fresh matching frames and a recent successful match within the configured window. |
| Use a smart card | Pair the card in **System Components**. On supported Touch ID panels, a match can request a fresh face check for the signature when macOS identifies the Mugshot card and automatic confirmation is enabled. Otherwise, confirm the empty Mugshot PIN yourself. |
| Test authentication | **Diagnostics** shows the configured order. Administrator and Privacy & Security tests request real macOS authorization and immediately release it. Scan tests do not unlock the Mac. |
| Restore another Mac | In **iCloud**, create an encrypted face/profile backup. On the destination Mac, select the backup, enter the same passphrase, and confirm the restore. Camera and display settings are device-specific. |
| Customize lock-screen behavior | In **macOS Session**, grant the requested permission, choose the display, and configure recognition triggers. |

## Screenshots

These captures show Mugshot 1.5.1. System permission labels vary with macOS.

| Terminal · sudo / Password Prompts | macOS Session |
| --- | --- |
| ![Local sudo and administrator prompt controls](.github/assets/screenshots/terminal-prompts.png) | ![Lock-screen controls and recognition triggers](.github/assets/screenshots/macos-session.png) |
| **Security** | **Notch & Motion** |
| ![Security settings for password dialogs, smart card and lock screen](.github/assets/screenshots/face-security.png) | ![Fusion and Glow settings and preview](.github/assets/screenshots/notch-motion.png) |

See **Customize lock-screen behavior** in the [setup guide](#setup-guide).

## Security and privacy

Mugshot uses a standard 2D camera. Photos or videos can fool webcam recognition even with spoof checks enabled. Choose the head-turn policy in **Security** based on where you enable recognition.

Recognition runs on the Mac. The scan history (1 to 90 days, under **Face › Data**) can also keep a picture of every successful authentication: off by default, stored in your Library folder, and deleted with the history. Optional iCloud Drive sync encrypts history and pictures with your passphrase first. What Mugshot learns from successful scans is used by the test scan only, never to unlock the Mac or approve a password prompt. Mugshot uses macOS Keychain to keep the optional login password locally for session unlock and supported password prompts. macOS requires you to grant camera and system permissions yourself. [Report vulnerabilities privately on GitHub](../../security/advisories/new).

## Troubleshooting and removal

If sudo still prompts for a password, check the component status and prompt order in **Terminal · sudo**. For a command-line status report, run `/Applications/Mugshot.app/Contents/MacOS/mugshotctl status`.

Use **Uninstall Mugshot…** in the app to restore macOS authentication rules and remove the integration. From Terminal, choose one of these commands.

```sh
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall --all
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall --all --delete-data
```

The first removes system components. `--all` also removes the app, helper, and saved password. Add `--delete-data` to remove enrolled faces and preferences. User cleanup applies only to the console account. On shared Macs, use `--keep-app` with `--all` until each user has cleared their own data. If cleanup fails, keep the signed app and retry.

## Credits

Mugshot is based on Lorenzo Coslado’s [macos-faceid](https://github.com/Lorenzo-Coslado/macos-faceid) and uses [OpenCV’s YuNet and SFace models](https://github.com/opencv/opencv_zoo). [MIT license](LICENSE) · [Release history](.github/assets/CHANGELOG.md)

Published downloads, Homebrew versions and release notes are managed in the [central distribution repository](https://github.com/hwajin-me/homebrew-tap).
