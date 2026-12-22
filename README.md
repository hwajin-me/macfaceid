<div align="center">

<img src="assets/logo.png" width="88" alt="Mugshot logo" />

# Mugshot

**Look at your Mac. Get back to work.**

Face recognition for `sudo` and your locked session. A native macOS menu bar app,
with an animated HUD that unfolds from the camera notch.

**Myong build · `us.myong.mugshot`**

This build uses its own app and helper identities. The upstream downloads below
install the original project. Automatic upstream updates are disabled in this build.

<img src="assets/readme/fusion-sudo.gif" width="960" alt="Fusion animation: the camera notch expands, scans a face, confirms recognition and folds away while a sudo command completes" />

<sub>Interface illustrations based on the current app. [Preview sources and wallpaper credit](docs/VISUALS.md).</sub>

</div>

## Mac-to-Mac sudo confirmation

See the [Korean provisioning, signing and notarization guide](docs/peer-approval.md)
for the CloudKit-enabled build. This opt-in second approval follows a local
Mugshot verification. Both Macs must be awake, unlocked, connected on the same
private IPv4 subnet and able to verify each other's signing keys in the same
private CloudKit database. Compare the request code on the two displays. The
request does not identify the shell command. The normal sudo password fallback
and credential cache remain in effect.

The optional lighting and head turn check compares nose movement against the
plane estimated from the eyes and mouth. It rejects poorly exposed samples and
requires another matching frame after slight movement. It adds latency and may
reject genuine users. It cannot measure physical depth or guarantee protection
against photos or video. See [local inference measurements](docs/recognition-performance.md).

## Recognition conditions and sync

Open **Preferences → Face recognition**. Turning recognition off stops the
recognition daemon and lock-screen controller. Every selected condition must
match. Missing readings pause recognition. Changes are checked every three
seconds and on location updates.

- **Wi-Fi** matches one exact SSID. Allow Location Services for network names.
- **Location** uses the Mac’s Core Location estimate. Set the center on site
  and select a radius. The estimated uncertainty must fit inside the radius.
  Readings expire after two minutes. A Mac may lack GPS.
- **Nearby iPhone** requires a paired device with a live Bluetooth connection
  and a signal of at least −65 dBm. A phone in a pocket may be disconnected.
  Signal and network names are convenience filters, never identity proofs.

Enable **Sync preferences via iCloud Drive** on each Mac. The first sync
imports an existing `Mugshot/Preferences-v1.json` or creates it. The app checks
every five seconds while running. iCloud delivery can take longer. Only the HUD and
hover/input triggers sync. Camera, sensitivity,
environment rules, unlock consent and passwords stay local. Face data uses a separate encrypted manual sync.

Use this build for interactive sudo through the installed PAM module and optional
unlock of a logged-in session. Administrator dialogs, including system extension
approval prompts in System Settings, can use Face ID while macOS still checks
the declared authorization rules. Login-keychain password dialogs are filled with
the stored login password after a Face ID match (macOS still checks it); Apple Pay
and other apps’ own authentication dialogs continue to use macOS authentication.

## Your face, your Mac

Run a `sudo` command, look at the camera, and Mugshot checks your face locally.
The **Fusion** HUD extends the camera notch while scanning, draws a green check
when it recognizes you, then folds away. On displays without a notch, it appears
as a separate capsule beneath the menu bar.

Mugshot also offers optional unlock for an **already logged-in, locked session**.
Enrollment, status, permissions and recognition preferences live in one native window.
You can add another appearance for glasses or different lighting and test recognition.
There is no chooser: when macOS would ask for your password, the scan starts by itself, and
if it does not recognize you macOS continues with its own prompt (Touch ID or password).

> [!IMPORTANT]
> Mugshot uses an ordinary 2D webcam, which can be fooled by a photo or video.
> It is a convenience project, not Apple's Face ID or a replacement for stronger
> authentication. Your normal password remains the fallback for `sudo`.

## Install with Homebrew (this fork)

Notarized releases of this fork are published as a Homebrew cask:

```bash
brew install --cask hwajin-me/tap/mugshot
```

The cask installs the same signed package as the Installer (app, sudo module,
administrator-prompt plug-in, safety guard). `brew uninstall --cask mugshot` first runs
Mugshot's own uninstaller, which restores the stock sudo and administrator rules, then
removes the files; `brew uninstall --zap --cask mugshot` also deletes your enrolled face data.

## Install and get started (upstream releases)

You need an **Apple Silicon Mac running macOS 14 or later** and a built-in or external
webcam. The packaged app includes its recognition engine and models; users do not
need Python, Homebrew or the source checkout.

### 1. Install the package

Download [**Mugshot.pkg**](https://github.com/Lorenzo-Coslado/macos-faceid/releases/latest/download/Mugshot.pkg),
open it and follow the macOS Installer. It places Mugshot in **Applications** and
opens setup in your logged-in session. The installer’s optional **sudo** component
is selected by default; deselect it if you only want to set up the app for now.

Enter the administrator password only in the macOS Installer. This approval installs
system components; it does not save your login password for lock-screen unlock.

Prefer a disk image? [Mugshot.dmg](https://github.com/Lorenzo-Coslado/macos-faceid/releases/latest/download/Mugshot.dmg)
is also available. Drag the app to Applications, then follow the app’s separate
helper and Full Disk Access setup if you want to enable `sudo`.

### 2. Register your face

Allow camera access when macOS asks. The enrollment window guides you through a
short capture. Face the camera in good light and move your head slightly.
Your enrolled face stays on this Mac.

<img src="assets/readme/onboarding.jpg" width="960" alt="Current Mugshot enrollment window on a macOS Sequoia desktop, with lighting, head movement and local privacy instructions" />

### 3. Check the status and try sudo

If you installed the package with its sudo component, the main window should show
**Ready** after enrollment. Run:

```bash
sudo -k && sudo true
```

Look at the camera while the HUD is open. Recognition allows the command to proceed.
If recognition fails, the engine is unavailable, or you click the HUD to skip the
scan, `sudo` continues to the normal authentication fallback.

Keep Mugshot running: its recognition engine runs as a child of the app.
Quitting Mugshot stops face recognition; it does not remove the sudo configuration.

<img src="assets/readme/settings.jpg" width="960" alt="Mugshot main window showing Ready, a registered face, sudo enabled, lock-screen unlock and recognition preferences" />

<details>
<summary>Enable sudo after installing from the disk image</summary>

Click **Enable** in Mugshot. The guided setup asks you to approve the privileged
helper in **System Settings → General → Login Items** and grant the helper
**Full Disk Access** so it can update the protected sudo PAM configuration.
The window checks each approval and continues when it is available.

The package installs the selected sudo component using the system Installer’s
privileges, so this separate helper setup is generally unnecessary at installation.
The app may still need its helper for later configuration changes or uninstallation.

</details>

## Unlock your locked session

After enrollment, setup offers optional lock-screen unlock. You can also open
**Lock Screen → Configure…** in the main window.

1. Allow camera access if it has not already been granted.
2. Enable **Mugshot** in **System Settings → Privacy & Security → Accessibility**.
   The setup window detects the approval and advances automatically.
3. Enter your **Mac login password in Mugshot**, then click **Enable**.
   Mugshot verifies it and stores it in this Mac’s Keychain.

<img src="assets/readme/setup.jpg" width="960" alt="Lock-screen setup after camera and Accessibility approval, waiting for the Mac login password" />

Open your MacBook while the session is locked to start a scan automatically. When
you lock the screen manually, click **Unlock with Mugshot** beneath the notch to
start a scan. You can also enable starting recognition without a click by leaving
the pointer on the button. With multiple displays connected, choose where the
button appears by clicking a display under **Lock Screen**. Mugshot uses the built-in
display by default and switches to the primary display when the built-in one is unavailable.

Turn on **Start recognition with a shortcut or a click** to start a scan with
your keyboard shortcut (Shift by default) or by clicking anywhere on the lock
screen. Click the shortcut in **macOS Session** to record one or more of Ctrl,
Option, Shift and Command.
Repeat the gesture after a failed scan to try again. If you start typing your
password, Mugshot lets you finish entering it.

Mugshot can unlock an existing session using the saved password. **It cannot
unlock FileVault or perform the first login after a restart.** This feature is off
by default. Disabling it deletes the saved password.

<img src="assets/readme/fusion-lock.gif" width="960" alt="Illustrated locked macOS session with the Fusion notch animation scanning and confirming recognition" />

macOS requires your explicit camera and Accessibility approvals. A download or
installer cannot grant those permissions on your behalf.

## Make it yours

In the main window, you can:

- **Add an appearance** without replacing your existing enrollment.
- Choose **Lenient**, **Balanced** or **Strict** recognition sensitivity.
- Enable or hide the **animated capsule**.
- In the **Terminal** (sudo), the scan starts by itself; if it does not recognize you, sudo
  asks for Touch ID or your password as usual. Native Touch ID rules stay in place.
- **Recognition** can require both pupils to face the camera on a matched frame.
  This experimental estimate may fail with glasses, poor lighting or head rotation.
- **Notch & Motion** controls size, animation and camera-free previews.
- Select a camera when more than one is available.
- Run a recognition test and copy diagnostics.

## Prompt order and safety net

- **Order (Settings › Terminal › Prompt order):**
  - sudo: *together* (default; the password prompt shows at once while Face ID scans, Touch ID
    follows a miss), *Face ID first*, *Touch ID first*, or *off*. Works in any local terminal app
    (Terminal, iTerm, Ghostty, Rex, tmux); SSH sessions never get Face ID.
  - Administrator dialogs: *together* (default; the dialog opens at once and is filled
    automatically), *Face ID first* (scan, then the dialog), or *off*. With *together*, when
    Touch ID can be used the dialog is left to Touch ID and typing for a grace period (default
    3 s, 0 to 10 s in Settings); if nothing was typed, Face ID scans and on a match types the
    stored login password and presses Return. Without Touch ID (lid closed, no sensor) the scan
    starts at once. Anything you type wins: that dialog is never filled. *Together* needs the
    stored login password and Accessibility; without them Face ID runs first.
  - Keychain password dialogs (on by default, can be turned off): filled the same way, but the
    dialog always stays on screen at least 3 s first so the request can be read and denied.
    macOS still checks the password, so only keychains that use the login password open. A
    confirm-access dialog filled this way grants that app access once (Return = Allow).
  - Other Apple system password fields (Touch ID *Use Password*, Privacy & Security, Touch ID,
    Lock Screen and Login Items settings, privacy and iCloud Keychain approvals): when such a
    prompt's only password field is focused and empty, a match types the login password; you
    press Return. Browsers, third-party apps, Keychain Access, Users & Groups, Wi-Fi and account
    fields are never filled.
  - If your sudoers grants `NOPASSWD`, sudo never asks and Face ID never runs.
- **Covered:** sudo in a local Terminal session, the screen-saver unlock, and administrator
  prompts (System Settings panes, installers, Finder changes in protected folders, Login Items,
  privileged helpers, VPN and content filters, Font Book, System keychain changes, and system
  extension approvals in System Settings and shared administrator authentication rules when
  those rights are plain administrator checks).
- True kernel-only gates that do not route through Authorization Services keep their native
  macOS behavior; the supported Face ID integration is the Authorization Plugin path.
- **Not covered:** the login window and FileVault, sudo over SSH or without a terminal, and
  keychains whose password differs from the login password.
- **Anti-spoofing:** with liveness on (the sealed default), two passive cues refuse a scan
  on top of the head-turn challenge: broad glare or cool sheen over the face (a screen or glossy
  print) on three frames, or a rectangle that tightly frames the face and moves with it (a
  phone, tablet or printed photo). They only refuse, never accept, and abstain when the face is
  too dark, too bright or too small. A frame in the background (monitor, door) does not move
  with your head and is ignored. A webcam still sees a flat image: a good video replay is not
  reliably stopped, so Face ID stays a convenience, with Touch ID and the password unchanged.
- **Failures:** if the engine, the app or the notch display stops, macOS shows its own prompt at
  once; the app restarts a crashed engine. A root guard (`us.myong.mugshot.guard`) puts back a
  missing PAM module within seconds, and restores the original macOS administrator rules when the
  plugin is missing or Mugshot is deleted.
- **Removing:** use Mugshot › Uninstall, or `sudo mugshotctl uninstall --all`. If the app was
  deleted in Finder, the administrator rules are restored automatically; the harmless sudo line
  can be removed with `sudo "/Library/Application Support/Mugshot/mugshot-guard" uninstall --sudo`.

## Privacy and security

Recognition runs on your Mac using OpenCV’s **YuNet** face detector and **SFace**
recognition model. Enrolled embeddings and local engine data live in
`~/Library/Application Support/faceid`. Face images are optional and off by default. **Face → Face library**
requires macOS authentication. It shows individual vectors, eye crops, aligned model
inputs, lighting and relative motion from new guided enrollments when saved.
A color map of motion between views cannot measure physical depth. Old vectors
are grouped under Legacy and have no recoverable photo.

**Face sync** is separate from preference sync. Unlock the library on each Mac,
enter the same dedicated passphrase of at least 12 characters and check iCloud.
Upload the local library on the source Mac. On the receiving Mac, check iCloud
and confirm replacement. This manual operation includes saved analysis images.
It replaces the chosen copy and does not merge or automatically propagate deletions.
The file in iCloud Drive is protected using AES-GCM and a salted PBKDF2-derived key.
The passphrase is not saved. Local files use account permissions. Lock-screen
passwords and permission grants stay on their original Mac.

The sudo PAM rule is `sufficient`: a failed match falls through to the remaining
system authentication rules. Optional lock-screen unlock uses a saved login password
and Accessibility keyboard events; it is not an integration with the Secure Enclave.

Read [SECURITY.md](SECURITY.md) for the threat model and private vulnerability reporting.

## Troubleshooting

<details>
<summary><b>Face recognition stops working after restarting the Mac</b></summary>

An older development installation may have left the Python LaunchAgent
`com.lorenzo.faceid` running alongside Mugshot. Both engines use the same socket,
so requests can reach the old Python process, which macOS may deny camera access.

Mugshot now disables and unloads this legacy job before starting its own engine.
The change persists across restarts and also runs after DMG and automatic updates.
The old configuration remains on disk; your enrolled face and permissions are kept.

</details>

<details>
<summary><b>Accessibility is enabled, but Mugshot still waits</b></summary>

Use the copy in **Applications** and open its **Configure…** setup. An older build
may have left an authorization tied to a different code signature.

For a stale grant, remove the old Mugshot entry with **−**, completely quit System
Settings, then reopen Accessibility. Add `/Applications/Mugshot.app` with **+** and
enable it. Use **Restart Mugshot and resume** in setup if the process still waits.
Do not rebuild or re-sign the app during this sequence.

Local builds now use a persistent signing certificate. Installing a compatible
rebuild preserves the permission identity. Migrating from an old ad-hoc build requires
fresh consent once; the package clears the incompatible Mugshot camera and
Accessibility entries before opening setup.

</details>

<details>
<summary><b>sudo still asks for a password</b></summary>

Open Mugshot and read the status at the top of its window. Check that your face is
registered and sudo is enabled, then click **Test**. Improve lighting or add an
appearance if recognition misses you. Use **Copy diagnostics** for a support report;
from a checkout, `bash scripts/diagnose.sh` checks the installed components.

</details>

<details>
<summary><b>The app cannot replace the existing copy in Applications</b></summary>

Use the package installer to update an app installed by a package. That copy can be
owned by root, so dragging another app over it may fail. Reopen the updated copy from
Applications after installation.

</details>

<details>
<summary><b>How do I uninstall Mugshot?</b></summary>

Click **Uninstall Mugshot…** at the bottom of the main window. The uninstaller removes
the sudo rule and PAM module, restores the system Touch ID rule, unregisters the helper
and login item, deletes the stored lock-screen password, and offers to remove your
face data and move the app to the Trash.

Dragging the app to the Trash alone leaves its system integration behind. If the app’s
helper setup prevents uninstallation, remove that integration from Terminal with the
signed manager binary (it restores the original macOS authorization rules first):

```bash
# System integration only (sudo, screen lock, administrator prompts):
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall
# Everything: rules, plugin, helper, Keychain password, permissions, receipts and the app.
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall --all
# Also delete enrolled faces, adaptive templates, preferences and caches:
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall --all --delete-data
```

`uninstall --all` restores the original authorization rules first. If any administrator
right cannot be restored, it stops and keeps the plugin and the app, so administrator
prompts keep working; run it again once the cause is fixed. Each step is idempotent.

</details>

## System integration (sudo, screen lock, administrator prompts)

Mugshot installs like a system component, never through a shell script:

| Part | Installed by | Where |
| --- | --- | --- |
| PAM module (`sudo`, screen lock) | `mugshotctl` / package / helper | `/usr/local/lib/pam`, `/etc/pam.d/sudo_local`, `/etc/pam.d/screensaver` |
| Authorization Plugin | `mugshotctl` / package / helper | `/Library/Security/SecurityAgentPlugins/MugshotAuth.bundle` |
| Authorization rules | `mugshotctl` | authorization database (original rules backed up) |

```bash
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl install     # or --sudo / --authorization
     /Applications/Mugshot.app/Contents/MacOS/mugshotctl status
sudo /Applications/Mugshot.app/Contents/MacOS/mugshotctl uninstall
```

For administrator prompts (System Settings locks, installers, `AuthorizationExecuteWithPrivileges`),
each wrapped right becomes "Mugshot **or** the original Apple rule" (`k-of-n = 1`). Face ID replaces the
password step, it does not add one: there is no chooser. The scan starts at once and the notch
HUD names what is asking. A miss, a cancel in the HUD, no face within a few seconds or an
unavailable engine all fall through to the unchanged macOS dialog, with Touch ID where supported. The plugin accepts only the Mugshot engine signed with its own
certificate, and only for an administrator at the console. Login, screen-lock, FileVault,
account and authorization-database rights are never wrapped. Apple's System Extensions
framework has no authentication extension point; Authorization Plugins are the supported
mechanism.

Face recognition is weaker than a password: anyone who looks like you, or a convincing
replica, may pass. Because there is no chooser, the sealed liveness check (a deliberate head
turn the HUD asks for) is what shows intent: keep it on so a program cannot get administrator
rights just because you are sitting in front of the camera.

## How it works

<img src="assets/architecture.svg" width="960" alt="Local recognition: sudo requests a face match through PAM, using the camera and enrolled faces. The engine drives the Fusion HUD and returns success or password fallback to PAM. Optional lock-screen unlock checks permissions and the session, then uses the saved Keychain password to send keyboard events to the locked session." />

The app owns the camera request in your login session. A root process such as sudo
asks the engine for recognition through the PAM module rather than trying to access
the camera itself. The lock-screen coordinator separately checks enrollment, feature
settings, password availability, session state and keyboard-event authorization.

## Build from source

<details>
<summary><b>Development, signing and verification</b></summary>

Use macOS 14+ on Apple Silicon and Xcode Command Line Tools. The engine and build tools are Swift; models are compiled locally with Core ML.

```bash
# From the root of this fork, select your Developer ID Application certificate.
export LOCAL_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
bash scripts/setup.sh && bash scripts/build-app.sh
```

This compiles the native engine and Core ML models and builds a development package at
`build/Mugshot-dev.pkg`. **Open that package to install**; nothing is installed by a
shell script. The package's install steps are the signed `mugshotctl` binary.

For a self-contained local app and package:

```bash
./scripts/build-standalone.sh
ALLOW_UNSIGNED_PKG=1 ./scripts/build-pkg.sh dist/Mugshot.app dist/Mugshot-local.pkg
```

The optional system-wide `sudo.pkg` component carries its own installer script
and PAM module from the signed app. Installer extracts these privately for the
installation. Deselect it to preserve existing PAM settings. The Swift helper
remains inside the app for later configuration through macOS Service Management.

Local builds use a persistent certificate in a dedicated keychain under
`~/Library/Application Support/Mugshot/Signing`. Keep that directory outside the
checkout. Initialization may ask for native administrator approval to trust the
certificate for code signing. If its identity is missing, restore it; builds refuse
to silently generate a replacement or use `LOCAL_SIGN_IDENTITY=-`.

An explicit `LOCAL_SIGN_IDENTITY` can select an existing signing certificate. Keep
that identity stable between builds. The package compares the old and new designated
requirements, verifies the installed payload and opens that exact app for setup.
`ALLOW_UNSIGNED_PKG=1` permits local test packaging; it does not notarize the app or
make the local certificate suitable for distribution to other Macs.

The public release pipeline requires **Developer ID Application**, **Developer ID
Installer**, and a `notarytool` profile (default: `faceid-notary`):

```bash
MARKETING_VERSION=1.2.0 BUILD_VERSION=9 ./scripts/build-release.sh
```

It signs the app, notarizes and staples the artifacts, and produces release packages
and disk images. Set `MARKETING_VERSION` and `BUILD_VERSION` for the candidate.
Use the same Developer ID team across releases. `BUILD_PKG=0` skips
the package. See the script headers for signing and notarization options.
DMG layout uses Finder automation; allow Automation access when prompted.
See [the release procedure](docs/RELEASE.md) for verification, draft preparation,
resuming notarization and the final public publication step.

Relevant checks:

```bash
bash tests/native/run-all.sh
bash scripts/check-lock-screen-setup.sh
MUGSHOT_TEST_REAL_SIGNING=1 bash tests/native/run-all.sh  # optional identity-backed signing checks
bash scripts/check-i18n.sh
```

The signing tests reproduce the old ad-hoc identity mismatch, confirm that different
builds with the persistent certificate remain compatible, and reject unsigned
resource changes. Permission tests use fixtures; they do not replace verification
on an installed app.

</details>

## Visual previews

The README assets come from a reusable [preview](docs/preview/index.html) with six
scenes, a real macOS Sequoia wallpaper, deterministic animation frames and controls
for scan, recognition, fallback and displays without a notch.

See [docs/VISUALS.md](docs/VISUALS.md) to run it locally and regenerate the stills and
GIFs. These are interface illustrations, not recordings of real authentication.

## Contributing and credits

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) and the
[Code of Conduct](CODE_OF_CONDUCT.md).

Built with Swift, SwiftUI, OpenCV and the [YuNet and SFace models](https://github.com/opencv/opencv_zoo).
Wallpaper attribution and visual asset sources are documented in [docs/VISUALS.md](docs/VISUALS.md).
Mugshot is independent of Apple.

Code is licensed under [MIT](LICENSE). Third-party artwork retains its own rights.
