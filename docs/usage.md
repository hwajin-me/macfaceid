# Using Mugshot in detail

The [README](../README.md) covers installation and first setup.

## Prompt order and safety net

![Terminal & Prompts showing installed components and prompt order](../assets/readme/terminal-prompts.jpg)

- **Order (Terminal & Prompts):**
  - sudo: *together* (default; the password prompt shows at once while Face ID scans, Touch ID
    follows a miss), *Face ID first*, *Touch ID first*, or *off*. Works in any local terminal app
    (Terminal, iTerm, Ghostty, Rex, tmux); SSH sessions never get Face ID.
  - Administrator dialogs: *together* (default; the dialog opens at once and is filled
    automatically), *Face ID first* (scan, then the dialog), or *off*. With *together*, when
    Touch ID can be used the dialog is left to Touch ID and typing for a grace period (0 to
    10 s in Settings › Security, default 0); if nothing was typed, Face ID scans and on a match types the
    stored login password and presses Return. Without Touch ID (lid closed, no sensor) the scan
    starts at once. Anything you type wins: that dialog is never filled. *Together* needs the
    stored login password and Accessibility; without them Face ID runs first.
  - Keychain password dialogs (on by default, can be turned off): filled the same way, but the
    minimum time the dialog stays on screen first is set in Settings › Security (0 s by default).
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
- **Anti-spoofing:** by default a frontal face with open eyes authenticates at once, as Face ID
  does. Two passive cues are judged on every scan. A screen or print outline around the face, or
  glare over it, makes the scan ask for a slight head turn; so do two scans in a row of someone
  else. An outline that moves with the face, or broad glare on three frames, refuses the scan.
  **Settings › Face › Security** can ask for the turn every time (most resistant), or only for
  administrator rights, sudo, keychain dialogs and the smart card. A webcam sees a flat image: a photo or video that shows no
  outline and no glare can pass the default, and a good replay is not reliably stopped by any
  setting. Face ID stays a convenience, with Touch ID and the password unchanged.
- **Failures:** if the engine, the app or the notch display stops, macOS shows its own prompt at
  once; the app restarts a crashed engine. A root guard (`us.myong.mugshot.guard`) puts back a
  missing PAM module within seconds, and restores the original macOS administrator rules when the
  plugin is missing or Mugshot is deleted.
- **Removing:** use Mugshot › Uninstall, or `sudo mugshotctl uninstall --all`. If the app was
  deleted in Finder, the administrator rules are restored automatically; the harmless sudo line
  can be removed with `sudo "/Library/Application Support/Mugshot/mugshot-guard" uninstall --sudo`.

## Unlock your locked session

After enrollment, setup offers optional lock-screen unlock. You can also open
**macOS Session** in Settings and click **Configure…**.

![Lock-screen setup sheet showing the permission checklist](../assets/readme/lock-screen-setup.jpg)

1. Allow camera access if it has not already been granted.
2. Enable **Mugshot** in **System Settings → Privacy & Security → Accessibility**. On macOS 27.3
   and later the page is **System & App Protection Override**: click **+**, choose Mugshot, then
   **Bypass System Protections**. The lock screen and password dialogs belong to macOS itself,
   so access to chosen apps only is not enough.
   The setup window detects the approval and advances automatically.
3. Enter your **Mac login password in Mugshot**, then click **Enable**.
   Mugshot verifies it and stores it in this Mac’s Keychain.

[macOS Session settings](../assets/readme/macos-session.jpg) show the available triggers.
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

macOS requires your explicit camera and Accessibility approvals. A download or
installer cannot grant those permissions on your behalf.

## Notch & Motion

Choose **Fusion** or **Glow**, select a notch size and animation speed, and click
**Preview** to see the capsule. Turning off **Animated notch capsule** hides it
during **Test Recognition** and removes the lock-screen button. sudo and
administrator prompts still display the capsule.

![Notch & Motion settings with Fusion and Glow styles and a Preview button](../assets/readme/notch-motion.jpg)

## Recognition conditions and sync

Open **Settings › Access Conditions**. Turning recognition off stops the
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
imports an existing `Mugshot/Preferences-v1.json` or creates it. The app checks periodically while running. iCloud delivery can take longer. Only the HUD and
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

## Mac-to-Mac sudo confirmation

See the [Korean setup guide](peer-approval.md) for the CloudKit requirements and pairing steps. This opt-in second approval follows a local
Mugshot verification. Both Macs must be awake, unlocked, connected on the same
private IPv4 subnet and able to verify each other's signing keys in the same
private CloudKit database. Compare the request code on the two displays. The
request does not identify the shell command. The normal sudo password fallback
and credential cache remain in effect.

The head turn compares nose movement against the plane estimated from the eyes and
mouth. It rejects poorly exposed samples and adds a second or two. It cannot measure
physical depth or guarantee protection against photos or video. See [local inference measurements](recognition-performance.md).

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
replica, may pass. There is no chooser, and by default a look at the camera is enough: while you
sit in front of this Mac, a request another program makes is approved as fast as your own. Turn on
**Settings › Face › Security › Always for administrator rights and keychain** to answer those with a deliberate
head turn, or **Security › Press Return yourself** to confirm filled dialogs.

## Privacy and security

Recognition runs on your Mac using OpenCV’s **YuNet** face detector and **SFace**
recognition model. Enrolled embeddings and local engine data live in
`~/Library/Application Support/faceid`. Face images are optional and off by default. **Face → Face library**
requires macOS authentication. **Face → Learning & Data** lists what is stored, what was
learned and the newest 10 of the last 50 scans (what asked, when, the result; never an image), and erases any of
it. Learned looks only help the test; to improve real scans, use **Add an appearance**. The library shows individual vectors, eye crops, aligned model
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

Read [SECURITY.md](../SECURITY.md) for the threat model and private vulnerability reporting.
