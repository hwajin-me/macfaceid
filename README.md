<div align="center">
  <img src=".github/assets/logo.png" width="104" alt="Mugshot app icon">
  <h1>Mugshot</h1>
  <p>Use your Mac’s camera to authenticate local macOS prompts and unlock an open session.</p>
  <p>macOS 14 or later · Apple silicon · <a href="../../releases">Download</a></p>
  <img src=".github/assets/screenshots/overview.jpg" width="860" alt="Mugshot Overview with recognition test and setup shortcuts">
</div>

## Install and set up

Download and open `Mugshot.pkg` from [GitHub Releases](../../releases), or install with Homebrew.

```sh
brew tap hwajin-me/tap
brew install --cask hwajin-me/tap/mugshot
```

If Homebrew asks you to trust the tap, run `brew trust --cask hwajin-me/tap/mugshot`.
Mugshot can check for updates from **Overview**.

1. Open Mugshot, allow camera access, and enroll your face in **Face**.
2. Select **Test Recognition** in **Overview**.
3. Open **Terminal & Prompts** to configure local sudo and administrator prompts. Run `sudo -k && sudo true` to test sudo.
4. Open **macOS Session** to set up lock-screen unlock or password autofill. Follow the permission checklist and enter your Mac login password in Mugshot.

On macOS 27.3, the setup sheet directs you to **System Settings › Privacy & Security › System & App Protection Override**. Add Mugshot and select **Bypass System Protections**. Earlier versions use **Accessibility** under **Privacy & Security**.

## Authentication

| Where | What Mugshot does |
| --- | --- |
| Local terminal sudo | Runs face recognition through PAM. **Terminal & Prompts** controls the order relative to Touch ID and password entry. |
| Administrator dialogs | Uses the Authorization plug-in or fills supported dialogs with the saved login password, depending on prompt order and permissions. |
| Supported Apple password dialogs | Fills a focused, empty password field after a match. Keychain dialogs require the matching keychain password. |
| Lock screen | Unlocks an existing session using the login password saved in this Mac’s Keychain. **macOS Session** controls the lock-screen button, display, and recognition triggers. |
| Optional smart card | Adds a CryptoTokenKit integration for supported macOS authentication prompts. Pair it in Mugshot. On newly configured accounts with a paired token, administrator dialogs default to macOS authentication. |

FileVault, first login after restart, SSH sudo, browsers, and third-party password fields are outside the supported scope. macOS password entry and available Touch ID remain fallback options.

## Settings

- **Camera** lets each Mac select a primary and backup camera. The optional AC-power setting keeps a running camera ready for the next scan without retaining idle frames.
- **Security** includes optional quick recognition after a successful scan. It requires three fresh matching frames within the configured window. Security also controls the head-turn challenge, attention checks, and pauses after failed recognition.
- **Access Conditions** lets you limit recognition to configured environments. Missing required readings pause recognition.
- **Notch & Motion** offers icon styles, animation speed, state-specific labels and messages, and a preview.
- **iCloud & Macs** contains optional encrypted iCloud face and profile backups. Camera and display choices are restored only for the Mac that saved them. Where peer approval is available, the other Mac requires local approval and the requesting Mac uses its own locally stored password.

## Screenshots

These captures show Mugshot 1.5.0. System permission labels vary with macOS.

| Terminal & Prompts | macOS Session |
| --- | --- |
| ![Local sudo and administrator prompt controls](.github/assets/screenshots/terminal-prompts.jpg) | ![Lock-screen controls and recognition triggers](.github/assets/screenshots/macos-session.jpg) |
| **Security** | **Notch & Motion** |
| ![Head-turn and recognition security settings](.github/assets/screenshots/face-security.jpg) | ![Fusion and Glow settings and preview](.github/assets/screenshots/notch-motion.jpg) |

See the [lock-screen setup checklist](.github/assets/screenshots/lock-screen-setup.jpg).

## Security and privacy

Mugshot uses a standard 2D camera. Photos or videos can fool webcam recognition even with spoof checks enabled. Choose the head-turn policy in **Security** based on where you enable recognition.

Recognition runs on the Mac. Mugshot uses macOS Keychain to keep the optional login password locally for session unlock and supported password prompts. macOS requires you to grant camera and system permissions yourself. [Report vulnerabilities privately on GitHub](../../security/advisories/new).

## Troubleshooting and removal

If sudo still prompts for a password, check the component status and prompt order in **Terminal & Prompts**. For a command-line status report, run `/Applications/Mugshot.app/Contents/MacOS/mugshotctl status`.

Use **Uninstall Mugshot…** in the app to restore macOS authentication rules and remove the integration. From Terminal, choose one of these commands.

```sh
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall --all
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall --all --delete-data
```

The first removes system components. `--all` also removes the app, helper, and saved password. Add `--delete-data` to remove enrolled faces and preferences.

## Credits

Mugshot is based on Lorenzo Coslado’s [macos-faceid](https://github.com/Lorenzo-Coslado/macos-faceid) and uses [OpenCV’s YuNet and SFace models](https://github.com/opencv/opencv_zoo). [MIT license](LICENSE) · [Release history](.github/assets/CHANGELOG.md)
