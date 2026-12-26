# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [2.1.6] - 2026-12-26

- A second request can no longer replace a pending paired-Mac check. Failed connection starts release the pairing controls, and changing Macs clears stale discovery results.
- Trackpad setup pauses when its sheet loses focus and releases the pointer during an interrupted drawing. Locking or switching users closes the sheet.
- The menu bar shows a count for overlapping macOS security prompts and flags prompts that need direct review.

## [2.1.5] - 2026-12-26

- Locking, sleeping or switching users closes History and cancels pending Face Library and profile authentication prompts. On macOS 15 and later, changing authentication settings also refreshes Touch ID availability.
- Lock-screen input monitoring recovers on wake and after switching users. Locking, sleeping or switching away stops interactive enrollment and dialog scans.
- Paired Macs retry discovery while the desktop is becoming available. History sync drops obsolete cache entries and skips sequence writes when the index is unchanged.
- History returns to All Macs when the selected Mac disappears or becomes unavailable. Refreshing clears the selection for older records without stable IDs.
- Large histories open and filter with fewer passes through the records. Settings search reuses localized terms and opens Recognition for confidence and camera options.
- The installer, disk image and signed Sparkle appcast now ship together so Homebrew can update from the same release.

## [2.1.4] - 2026-12-26

- A second keychain prompt that asks for a user name and password in the same window is filled as the first one was.
- Administrator prompts that offer "Touch ID or enter your PIN", such as those for system extensions, are answered by your face, as is their PIN sheet. The PIN stays empty and is only confirmed for your account when Mugshot's is the only smart card.

## [2.1.3] - 2026-12-25

- A second administrator or keychain password prompt is filled as the first one was, including when macOS reuses the same window; a password Mac refuses is not sent again and again.
- Other apps can use the camera while Always keep the camera on is set: Mugshot does not change the format another app is streaming in.
- Drawn patterns: a finger can start a little further from the first point, a brief brush of another finger no longer cancels the stroke, and each point is felt as it is reached.
- Finger shapes: a single finger flicker during a hold no longer restarts it.

## [2.1.2] - 2026-12-25

- Settings › General › Always keep the camera on: the camera runs from the start and comes back after sleep, a restart of the engine or use by another app, instead of only staying on after a scan. Test scans, dialogs and sudo share it.
- sudo in Terminal asks for your face, your trackpad pattern, Touch ID and the password at the same time; the first to succeed is used and the others close. Update the sudo component to get it.
- Turning on Touch ID for sudo no longer ends in "Operation not permitted": Mugshot opens Full Disk Access and says what to turn on.
- Finger shapes accept a less exact placement.
- The nine points of a drawn path are a phone-sized square in the middle of the trackpad instead of all of it. Paths you already set stay valid.

## [2.1.1] - 2026-12-25

- The menu bar icon pulses while your face is being scanned.

## [2.1.0] - 2026-12-24

- Use a trackpad pattern instead of your face for sudo, administrator and system password dialogs (Beta): hold four or five fingers in your own shape, or draw a path over nine points. Unlocking the Mac with a pattern is a separate option, off by default.
- Browse the authentication history, keep it for 1, 7, 30, 60 or 90 days, and optionally keep a picture of every successful authentication as HEIC, JPG or WebP. History and pictures can sync between your Macs through iCloud Drive, encrypted with your passphrase.
- Every successful scan strengthens the learned look it resembles, and a stranger weakens it. Learned looks are used by the test scan only.
- Diagnostics shows whether each feature is set up and working, and can repair it. Touch ID for sudo can be turned on there.
- Answer administrator prompts when a sandboxed app saves into a protected folder. Install the signed package to refresh the system components.
- Feel a light tap when the pointer reaches the notch, and change the notch texts. Long texts shrink before they are cut off.
- Password dialogs and the lock screen are now filled after a face match even if you typed something meanwhile: Mugshot waits for a pause, then replaces it. An empty account name gets your full name, as macOS shows it.
- Smart-card PIN panels, preference sync through iCloud Drive and paired-Mac approval are more reliable.
- A pause after failed attempts, or a head turn asked for, now also applies to a request that was waiting for the camera.
- After a changed login password is refused twice, password dialogs are no longer filled with the old one. Settings asks you to save the new one.
- A pause after failed attempts now survives a restart of the recognition engine. The count is kept by the system helper, out of reach of other programs of your account.
- Uninstalling no longer waits for iCloud without end, and pictures without a history entry and files of interrupted writes are removed.
- The notch preview in Settings no longer animates without end, which kept the processor busy while the window was open.
- Mac unlock scans again when the camera was still busy, starts by key or shortcut also when Mugshot opens on a locked screen, and a click on the notch ends a wait for the paired Mac.
- The sealed settings file can be read only by the system and by accounts enrolled on this Mac.
- While preferences sync through iCloud Drive, switching profiles no longer replaces newer synced settings on your other Macs, and two Macs that changed them offline sync again. Removing a profile asks first.

## [2.0.7] - 2026-12-24

- Find settings from the sidebar using English or Korean search terms.
- Keep the last camera ready after a scan based on power, charging state, saved places, Mac, camera name or specific device. Existing plugged-in settings keep their original behavior.
- Start quietly at login. Reopen Mugshot or use the menu bar to show settings.
- Identify the safety guard and authentication components as part of Mugshot in macOS. Install the signed package to refresh the system components.

## [2.0.6] - 2026-12-23

- Keep Mugshot first by default and add an option to run an existing pam_reattach rule first.
- Recognize administrator prompts for the System keychain, preserve user input and leave Allow or Deny to the user.
- Improve recovery after interrupted installation or removal and report incomplete cleanup.
- Reduce repeated checks in Settings and speed up processing of fragmented enrollment frames.

## [2.0.5] - 2026-12-23

- Use the central signed Sparkle feed for automatic and manual updates.

## [2.0.4] - 2026-12-23

- Omit computer names from peer approval requests.
- Remove personal paths, camera names, authorization details and face scores from new daemon logs.
- Keep raw logs out of diagnostic summaries and request a short description in bug reports.

## [2.0.3] - 2026-12-23

- Improve the Notch & Motion preview and separate profile management from recognition conditions.
- Store face security, recognition and appearance settings by profile, with encrypted profile sync.
- Switch profiles automatically by Wi-Fi SSID, location, Mac device ID or nearby iPhone. Pause recognition when no profile or multiple profiles match.
- Keep up to 50 scan records for 30 days and clear expired records daily.
- Show the camera standby setting in General and Face even when no camera is detected.

## [2.0.2] - 2026-12-23

- Release the idle camera when another app starts using it or frames stop arriving on AC power.
- Avoid changing the active device format while another application is capturing video.
- Install Mugshot from the Homebrew tap in the renamed Mugshot repository.

## [2.0.1] - 2026-12-23

- Skip writes to unchanged PAM profiles during installation and rollback.
- Preserve the PAM module when a profile still references it and report incomplete removal.
- Report PAM and administrator authorization component versions separately and flag missing referenced modules.

## [2.0.0] - 2026-12-23

- Validate documentation links and screenshot references in CI.
- Add General settings for launch at login, Dock and menu bar visibility, and menu bar icons.
- Add an Updates page with manual checks, automatic update controls, and the last check time.
- Show version, face enrollment, camera, smart card and iCloud status in Overview.
- Restore focus to the original administrator dialog within a bounded retry when the user has not switched targets.
- Add customizable notch border color, glow color, spread and brightness, with iCloud profile sync.
- Add an opt-in to restore the original administrator prompt after a click elsewhere.
- Add English, Korean and Japanese setup guides and transparent HUD preview captures.

## [1.5.2] - 2026-12-23

- Add per-Mac primary and backup cameras, optional camera reuse on AC power, and three-frame quick recognition.
- Add custom notch icons, animation speeds, and state-specific messages.
- Preserve device-specific camera and display choices during iCloud profile restore.
- Continue face scanning during manual entry and stop automatic submission when the input, focus, or dialog changes.
- Default to macOS authentication for newly configured accounts with a paired Mugshot smart card.

## [1.5.1] - 2026-12-23

### Added

- Optional blink and horizontal gaze checks in Face Security.
- Per-profile and per-device settings, and iCloud synchronization for settings and face libraries.

### Fixed

- Dismiss the notch promptly when another authentication method completes.
- Establish a frontal reference before prompting for a head turn.
- Skip redundant eye analysis and avoid opening the camera for expired requests.

## [1.5.0] - 2026-12-23

### Added
- Settings › Face holds everything about the face in one place: enrolled faces and library, camera, sensitivity and model self-test, security, and what was learned and stored, with a history of the last 50 scans and a way to erase each.
- Learned looks can be listed and forgotten one by one. Only the test uses them.
- "Require attention": the face must be towards the camera with the eyes open.
- "Always for administrator rights and keychain": sudo, administrator and keychain dialogs and the smart card can require a head turn on their own.
- Two failed scans in a row make the next one ask for a head turn.

### Changed
- A frontal face now authenticates at once. The head turn is asked only when something looks wrong (an outline or glare around the face, or failed scans). Until an administrator confirms the new setting, an existing installation keeps asking every time; **Settings › Face › Security › Head turn › Always** keeps it that way.
- The camera opens about 0.1 s sooner after the first scan, and a scan with nobody usable in view hands back to macOS early.
- The test-only gaze check is gone; "Require attention" applies to every scan.
- Someone smaller in the background no longer stops a scan.
- Changed settings are no longer reported as "paused": Face ID keeps working with the previous ones until they are confirmed.
- The administrator dialog and the banner name every setting that would change, and Restore goes back to the confirmed ones. Face ID never answers that dialog itself.
- "Press Return yourself", the keychain wait and turning keychain or system autofill off are confirmed by an administrator too, so another program cannot switch them off.
- Refreshed the documentation and app screenshots.

### Fixed
- An update installs at once even when the setup sheet is open; it used to wait until Mugshot was quit.

### Security
- The PAM module, the authorization plug-in, the smart card and the app accept only the engine installed in Applications. A signed engine from an older release could be run elsewhere and answer without the newer limits.
- Only root modules can ask for sudo and administrator checks, and scans that hover around the threshold make the next one ask for a head turn.

## [1.4.3] - 2026-12-22

### Added
- Automatic updates from this repository's GitHub releases, signed with EdDSA on top of Developer ID; the switch is in Overview. The Homebrew tap follows the same releases.
- Face ID as a smart card (CryptoTokenKit extension), off by default: `sudo mugshotctl token on`. Apple's own sudo and administrator dialogs then accept a face match (PIN left empty) or the login password in the PIN field; no password is stored or typed. The key stays in the Secure Enclave behind a keychain group only the extension and its host app may use, which needs a Developer ID provisioning profile; builds without one leave the extension out. `token off` and a full uninstall restore the account exactly.
- Settings: "Face ID as a smart card" switch under System Components.
- Face ID pauses for two minutes after five scans in a row that saw someone else or a picture; the password and Touch ID keep working.
- Settings › Security: press Return yourself in filled dialogs, wait before keychain access, how many failed scans pause Face ID and for how long, recent input and head turn for the smart card, and scanning when the lid opens. Scan and smart-card limits are part of the root-owned seal, so changing them takes an administrator.

### Changed
- Shorter README for this fork; the details moved to `docs/usage.md`.
- The default notarytool profile is named `faceid`.
- Settings: clearer page and switch names, access conditions greyed out while off, Cmd+, opens the window, the setup sheet is no longer clipped. The notch capsule has shorter text, better contrast and VoiceOver announcements.
- Settings: one place for each sudo control, neutral buttons (green only means "on"), segmented controls under their labels, Lenient/Strict slider ends, a preview of the lock-screen triggers before setup, and a link that opens Face Library. The main button is dark green in Light mode.
- Settings window in the macOS 26 design: full-height glass sidebar with coloured icons, page titles in the toolbar, glass main buttons and sheets, menus instead of long sliders, shorter descriptions. macOS 14 and 15 keep the previous look.
- The menu header fits every language, lists administrator prompts and says when an access condition pauses Face ID.
- Terminal sudo: Ctrl-C and Ctrl-\ work at the "Password or Face ID" prompt and during a scan (sudo blocks both around PAM, so they were ignored for up to 300 s). A password already typed at the lock screen is checked at once instead of after a scan.
- The authorization plug-in scans on a worker thread: cancelling a dialog stops the scan at once, and other authorizations in the same host no longer wait for it.
- Lock screen: a scan never types after keys the user pressed, stops when the screen is unlocked another way, and a rejected stored password is counted even when the user then unlocks by hand (it was tried again at every lock).
- Paired Mac: a seal made with an old requester key is renewed (approvals were always refused), the listener reconnects by itself, and a withdrawn request closes its prompt on the other Mac.
- The engine answers before it stops the camera and plays the HUD animation, restarts even when its launch fails, and a HUD that dies no longer keeps a core busy.
- Idle: the dialog check wakes the app once a second instead of eight times, and the stored password is looked up once a minute instead of every 2 s.
- Dialog Face ID fixes: typing the password stops a scan started ahead of the dialog, a hung app in front no longer stalls Mugshot (Accessibility calls time out after 0.25 s), polling slows down again after SecurityAgent quits, a field is never typed into on top of a value already set, typing through screen sharing counts as typing, and keychain texts containing "pin" inside a word are recognised.
- Faster dialog Face ID: the camera starts the moment a prompt is seen (for administrator rights, already when the engine hands the right to the dialog, before the window is drawn), the app asks the engine over its socket instead of launching a client, and the grace period (now 0 s by default, keychain included) only holds back the typing. Prompts are looked at every 0.12 s while an Apple prompt app is in front, at once when one comes to the front, and about once a second otherwise.
- Lower idle CPU: autofill eligibility (a Keychain read) is cached for 2 s instead of read on every tick, iCloud preference sync skips file coordination when nothing changed (every 10 s), and the setup sheet no longer redraws on every poll (about 4 % to 1 %).
- Administrator and keychain dialogs are also recognised when SecurityAgent shows no Accessibility tree: from the window list, the owner of secure keyboard input, the engine's note that it handed an administrator right to the dialog, and a keychain window title when readable. Unidentified windows are never filled; any key the user presses wins. This path only decides once the tree stayed unreadable for a moment, and keys go to SecurityAgent's process only; `faceid.dialogSignals` turns it off. Each step is logged (subsystem us.myong.mugshot, category dialog).
- Keystroke autofill into a password field stops when another process takes secure keyboard input.
- Autofill sets the password field in one step when Apple's field allows it (verified by length), otherwise types it while the field keeps focus; it submits through the dialog's default button only when the full password is in place. The Touch ID panel's "Use Password" is pressed after the grace period, then filled.
- Notarization: the release build checks for the Developer ID Installer certificate and the notary profile up front, prints the notary log on rejection, validates every staple, and `scripts/check-signatures.sh` requires a valid signature, hardened runtime, secure timestamp and one team on every Mach-O.
- Peer-Mac approval only accepts the requester key sealed at enrollment; the helper serializes changes, and the installer rolls back a failed sudo or authorization install whole.
- Settings changes restart the engine once (debounced) instead of on every sync; lock-screen input polling is lighter.
- The authorization plug-in sources are now tracked, so a clean clone builds.
- Anti-spoofing ignores a moving camera: the device cue measures scene motion (block matching outside the face) and only counts a frame that moves with the face against the scene.
- A peer-Mac request is withdrawn when the scan that asked for it is cancelled or times out (PEER_CANCEL), so the other Mac stops asking.
- Release signing covers the shipped gaze-check helper; unused helpers (camera-list, touchid-helper, auth-modal), scripts, assets, configuration knobs and 49 unused strings are removed.
- Anti-spoofing: with liveness on, a scan is refused when broad glare or cool sheen covers the face (screen, glossy print) or a rectangle tightly frames the face and moves with it (phone, tablet, printed photo). Deny-only, tied to the sealed liveness setting.
- Homebrew: `brew install --cask hwajin-me/tap/mugshot` installs the notarized package; `scripts/make-cask.sh` writes the cask and `scripts/release.sh --publish` updates the tap. Releases go to this fork; the Sparkle feed is optional.
- Settings › Terminal › Prompt order chooses how sudo asks (together with the password, Face ID first, Touch ID first, or off) and how administrator dialogs ask (Face ID while the dialog is open, Face ID before it, or off). sudo behaves the same in every local terminal app (Terminal, iTerm, Ghostty, Rex, tmux).
- Administrator dialogs open at once while Face ID scans; Touch ID and typing keep working. On a match Mugshot types the stored login password into Apple's dialog, which still checks it. Keychain password dialogs are filled the same way (on by default, at least 3 s on screen first). When Touch ID can be used, administrator dialogs first wait a grace period (default 3 s) for Touch ID or typing; with nothing typed, Face ID scans and on a match types the password and presses Return. Anything you type wins.
- Face ID autofill for Apple system password fields (Touch ID "Use Password", Privacy & Security, Touch ID, Lock Screen and Login Items settings, privacy and iCloud Keychain approvals): when the only password field of such a prompt is focused and empty, Face ID scans and, on a match, types the stored login password without pressing Return. Browsers, other apps and fields for other secrets are never filled. Each field is scanned once. On by default; Settings › Terminal.
- Password typing stops at once if the screen unlocks or the dialog field loses focus, and never appends to what you already typed.
- A match needs the best template and the enrolled average to agree: one outlier template no longer carries a match.
- sudo in Terminal asks for Face ID and the password at the same time: the scan runs while the prompt is open, and whichever succeeds first wins. Return alone goes straight to Touch ID or the macOS password prompt.
- Settings › Terminal › System Components installs or removes the sudo/screen-saver module and the administrator-prompt plug-in one by one; the safety guard follows automatically.
- More administrator prompts offer Face ID: Finder changes in protected folders, privileged helpers, Login Items, VPN and content filters, Font Book, System keychain changes, accessibility and Screen Time settings, macOS installers, and system extension approvals in System Settings and administrator dialogs delegating to the shared `authenticate-admin-nonshared` rule when it is a plain administrator check.
- The app restarts a crashed engine (1 to 30 s backoff); the engine exits with the app, so a relaunched app never finds an orphan holding the socket.
- A root safety guard (`us.myong.mugshot.guard`) restores the signed PAM module or puts back the original macOS authorization rules within seconds when a component is missing, foreign or in an untrusted folder, so Touch ID and the password always keep working.
- sudo only offers Face ID in a local console session with a terminal (no SSH or remote audit session).
- Turning on Face ID for sudo and administrator prompts from the app now needs an administrator confirmation.
- Automatic re-seals (package updates, `mugshotctl install`) can only tighten the sealed policy.
- On a Mac whose only camera is one external webcam, Automatic seals that camera; with several external cameras Settings asks you to choose one.
- The package refuses to replace a newer installed build.
- The recognition models run on the CPU only (deterministic, matches the parity tests, faster start).
- A paired-Mac request gives up after 8 s when the other Mac cannot be reached (it used to wait 32 s).

- Face ID replaces the password or Touch ID step instead of adding one. The
  Face ID / Touch ID / Password chooser is gone: when sudo, System Settings or an
  administrator prompt asks, the scan starts at once and the notch HUD names
  what is asking. If you are not recognized within a few seconds, or you cancel
  in the HUD, macOS continues with its own password or Touch ID prompt.
- The recognition engine is now native Swift with Core ML (YuNet detection and
  SFace recognition converted once to Core ML). The app no longer bundles
  Python or OpenCV. Existing enrollments keep
  working: the stored embeddings and the root enrollment seal are unchanged.
- Face ID is installed and managed like a system component: a signed
  `mugshotctl` and a scriptless installer package add the authorization plugin
  (System Settings and administrator prompts), the sudo and screensaver PAM
  rules and a root helper, and remove them on uninstall.
- Privileged checks (lock screen, sudo, authorization) use only the root-owned
  enrollment seal: its threshold, liveness, sealed camera and paired Mac. Virtual
  cameras are refused, and adaptive learning never applies to them.
- Approval from another of your Macs is verified by the engine against the
  paired Mac's sealed key. Pair a Mac from Settings before requiring it; the
  lock screen and the HUD now wait for the approval ("Approve on your other Mac").

### Removed
- `scripts/build-app.sh`, the logo generator, an unused preview and old screenshots.

### Fixed
- `brew upgrade` keeps the enrolled face, the stored password and the permissions.
- System Settings no longer starts a face scan right after Touch ID or a password: when macOS already accepts the last authentication, Mugshot steps aside without a scan.
- macOS 27.3 (System & App Protection Override): Mugshot asks for the access it needs by name, checks that exact access, and explains how to add it.
- The engine restarts when a hung camera driver never gives the camera back, and a full log pipe no longer blocks it.
- Lock screen: characters typed before a scan started are erased first, so the stored password is no longer added after them.
- Release builds include the smart card (it was left out when the certificate was given by name), and stop if it cannot be built.
- A signing certificate present in several keychains no longer stops the build.
- The app waits for the old engine to exit before starting another.
- An uninstall stops, instead of going on, when the smart card cannot be unpaired from the account.
- Lock-screen unlock typed only the first 20 characters of longer login passwords.
- Approval requests to another Mac failed when "Allow requests from my Macs" was off although a peer was required.
- PAM profiles are replaced atomically; uninstall restores the screen-saver profile and /etc/pam.d/sudo byte for byte and removes a sudo_local that only held Mugshot.
- The safety guard repairs a missing module immediately and unloads itself when it is removed.

- A drag-installed or user-owned copy now says to reinstall with the package
  instead of showing Face ID as ready while privileged checks fail.
- Turning off sudo no longer removes the seal that lock-screen unlock needs.
- Seal status is refreshed when the menu opens and is shown next to the test
  result; a threshold changed but not sealed is reported.
- Uninstall removes the seal and its authorization right for every setup.
- The app icon and Face ID glyph render green on dark again.

### Security
- The app is signed without `disable-library-validation`: a copy with a replaced framework could run foreign code under Mugshot's identity.
- The smart card only signs when the session is on screen and unlocked and the keyboard or mouse was just used (not over SSH, not for an unattended `sudo -S`).
- Turning the smart card on is limited to the user at the screen and refuses an app replaced meanwhile.

## [1.4.2] - 2026-12-11

### Added

- Start face recognition on the lock screen with a click anywhere or a custom
  keyboard shortcut. Turn it on in **macOS Session** and use Ctrl, Option,
  Shift or Command, alone or in combination. The option is off by default.
  After a failed scan, click again or repeat the shortcut to retry.
  ([#25](https://github.com/Lorenzo-Coslado/macos-faceid/issues/25))

## [1.4.1] - 2026-12-11

### Fixed

- Sparkle updates preserve strict code-signature verification. The disk image
  ships the signed app without the Finder metadata that hid its file extension.

## [1.4.0] - 2026-12-11

### Changed

- Redesigned the native Mugshot home window. The recognition test, enrollment
  status and Terminal controls are now available from the home screen.
- Adding a face appearance previews glasses, a moustache and a cap on the
  original Mugshot icon. The interface respects macOS Reduce Motion.

### Fixed

- Manually locking the Mac keeps the camera idle until you choose **Unlock with
  Mugshot**. You can enable hover to start a scan. Opening the MacBook lid still
  starts recognition automatically when the session is locked.
- Fusion uses the built-in display by default, even when an external display
  is primary. Choose a different display in Session macOS when multiple displays
  are available. ([#25](https://github.com/Lorenzo-Coslado/macos-faceid/issues/25))

## [1.3.1] - 2026-11-09

### Fixed

- Disable and unload the legacy Python LaunchAgent before starting Mugshot's
  recognition engine. Older installations could otherwise start both engines at
  login, sending requests to a Python process without camera access. The migration
  preserves the legacy configuration, enrolled faces and existing permissions.

## [1.3.0] - 2026-10-21

### Added

- Face enrollment expands from the camera notch with a live, mirrored camera
  preview and 72 green ticks showing the head angles actually captured.
- Two guided scans cover eight head directions, with a Continue step between scans
  and positioning instructions when the face is too close, too far away or off-center.
  Capture pauses when multiple faces are visible. Camera frames stay in memory.

### Fixed

- Large camera events are decoded across pipe reads without losing preview frames
  or the final completion event. Closing enrollment or pressing Escape stops capture,
  and stale events from an earlier session cannot affect a new scan.
- Enrollment uses the selected camera and preserves existing face data when a scan
  is interrupted. Adding an appearance retains the previously enrolled samples.

## [1.2.0] - 2026-10-15

### Added

- Optional face unlock for an already logged-in, locked session, with a continuous
  camera, Accessibility and Mac login-password setup. FileVault and first login
  after a restart still require normal authentication.
- Fusion: a taller animated HUD attached to the camera notch, with scanning,
  recognition and password-fallback states. Displays without a notch use a capsule.
- Reusable macOS documentation previews and new README animations and images.

### Fixed

- Local rebuilds now keep a persistent signing certificate instead of invalidating
  macOS consent every time a HUD resource changes. Migration to Developer ID is
  explicit; compatible updates preserve the application's permission identity.
- Signature resources remain readable after Installer changes their owner to root.
  Packages validate the installed signature as the logged-in user before setup.
- Lock-screen password events target the genuine Apple loginwindow process. Session,
  feature state and permissions are rechecked after Keychain retrieval; changing
  users or unlocking concurrently cancels delivery instead of typing into another app.
- Stale permission dialogs no longer repeat on every configuration attempt. Setup
  resumes after restart and detects camera and Accessibility approvals automatically.
- Packages stop the previous app, install into Applications, verify the exact
  executable and open that copy rather than a development URL handler.

### Release tooling

- Distribution verifies Developer ID, hardened runtime, timestamps, notarization,
  Gatekeeper, package payload permissions and Sparkle signatures against the embedded
  public key. Releases are tied to a clean source commit with successful CI.
- Release preparation creates a GitHub draft. Existing notarized artifacts can be
  resumed without rebuilding, and public releases cannot be silently overwritten.
- DMG layout is generated without opening or automating Finder.

### Fixed

- A `sudo` you did not look at cost eight seconds of a saturated core. The recognition
  loop spent its whole budget even when the camera had not seen a single face — the
  common case, since you type the command and keep reading your screen. Measured on an
  M-series Air, a scan that runs to its budget burns 7.55 s of CPU over 162 frames,
  webcam and capsule on top. It now gives up after three seconds without any face
  (`FACEID_NO_FACE_ABORT`), which is where the password prompt was heading anyway; the
  full budget still applies as soon as somebody is actually detected.
- Enrolment held the camera indefinitely. Its capture loop had no time budget at all,
  unlike the verification loop, so an enrolment nobody completed kept the webcam and a
  core busy until the end of the session. It now stops after a minute
  (`FACEID_ENROLL_TIMEOUT`) and reports why instead of waiting forever.
- Closing the enrolment window left the scan running behind it. `cancel()` existed but
  was never called from anywhere, and the window merely hides itself, so the engine
  went on filming with the green light on and nothing to say so. Closing the window now
  cancels the scan, and reopening enrolment no longer starts a second one alongside the
  first.

### Changed

- The build now installs from `requirements-lock.txt` instead of the version ranges.
  Every build used to take whatever PyPI served that day, so two builds of the same
  Mugshot version did not necessarily contain the same OpenCV. For something that
  guards `sudo`, what goes into the bundle should be a decision, not a date.
- `scripts/download-models.sh` verifies the SHA-256 of both ONNX models. They are
  pulled from the zoo's `main` branch, where a file can change under the same name —
  and `COSINE_THRESHOLD` is calibrated for this exact SFace model, as are the
  `embeddings.npy` people already enrolled. A silent swap would have moved the
  threshold's meaning with nothing to catch it.
- Dependabot no longer proposes OpenCV 5. Measured against 4.14, SFace itself is
  numerically identical (cosine 1.000000 on fixed inputs), but `alignCrop` changed
  interpolation — 62 % of the pixels in the 112×112 crop differ. The move is a
  deliberate pass with a threshold re-measured on real faces, not an automated bump.

## [1.1.1] - 2026-08-18

### Fixed

- The installer package installed somewhere else entirely. macOS looks for a bundle
  already carrying the same identifier and installs over *that* — bundle relocation — so
  on any machine holding another copy the app never reached Applications:
  `PackageKit: Applications/Mugshot.app relocated to …/dist/Mugshot.app`. Relocation is
  decided per bundle through a component plist, not by the package-level
  `relocatable="false"`; the `<relocate>` block is now gone.
- The package's postinstall then failed behind it, looking for the app at a hardcoded
  `/Applications`. It exits 0 when it cannot find it, so `sudo` silently went unwired
  while the installer reported success. It now derives the path from the target volume.
- Uninstalling, and disabling sudo, did nothing after a package install. That path writes
  the sudo rule with the installer's own privileges, so no helper is ever registered and
  the XPC call went to a service that does not exist. Both now register the helper on
  demand, and failures surface as an alert with the terminal command on offer, rather
  than as grey text at the bottom of a scrolling window.
- The installer's welcome page displayed its own markup: the file opened with an HTML
  comment and had no doctype, so the Installer rendered the source as plain text.
- The one choice the package asks about was hidden behind a Customize button nobody
  clicks. The Installation Type step now opens on the list, and the package states that
  it installs system-wide instead of letting the destination step vanish unexplained.
- `finish-release.sh` stapled the notarized disk image, then deleted it and rebuilt one
  with `hdiutil` — a different file, with no ticket at Apple. Anyone using it would have
  shipped an unnotarized image believing otherwise.

### Changed

- The README leads with the installer package: one password instead of two macOS
  permissions. The disk image stays available for those who prefer dragging.
- Screenshots redone from the current build.


## [1.1.0] - 2026-08-14

### Added

- Opening Mugshot now opens a window. It used to place an icon in the menu bar and show
  nothing, and clicking the app again while it ran did nothing at all — reopening was
  never handled. The window stays hidden when macOS launches the app at login.
- That window opens on a one-line verdict — *Ready*, *No face registered yet*, or *Not
  enabled for sudo* — next to the button that fixes what is missing.
- Enabling Face ID for sudo is now a list of the macOS approvals it requires. Each step
  ticks itself off when you grant it, so you never re-flip a switch you already flipped.
  The helper is asked whether it can write to `/etc/pam.d` before the attempt, instead of
  the answer being inferred from a failure halfway through.
- **Uninstall Mugshot…**, which undoes the `sudo` rule, restores the system Touch ID
  rule, unregisters the helper and the login item, and offers to delete the enrolled
  face. Dragging the app to the Trash left all of that behind, including system Touch ID
  for `sudo`, which stayed switched off with no way to restore it from the interface.
- **Add an appearance…**, which adds to the enrolled face instead of replacing it —
  glasses, a beard, evening light.
- Quitting while Face ID for sudo is on now says what that costs, since it silently sent
  `sudo` back to the password prompt.
- An installer package (`scripts/build-pkg.sh`, wired into `build-release.sh`). The
  system Installer already runs as root with the right to write `/etc/pam.d`, so a single
  password replaces the two approvals — and it puts the app in Applications itself.
  Enabling `sudo` is an optional, pre-selected choice in the installer. It is signed with
  a *Developer ID Installer* identity, which macOS requires for packages and which is
  distinct from the Application identity that signs the app; `BUILD_PKG=0` skips it.
- Offering to move the app to Applications when launched from elsewhere, instead of only
  explaining the problem.
- Sensitivity as three named levels, the raw cosine value kept under *Advanced*.
- **Copy diagnostics** in the window, and `diagnose.sh` shipped inside the bundle — it
  previously required cloning the repository.

### Changed

- No choice panel before each `sudo` by default: the scan starts straight away. Clicking
  the capsule falls back to the password without waiting for the timeout. The panel
  remains available in Settings.
- The camera opens through AVFoundation explicitly at 640×480, and warm-up now stops once
  exposure settles rather than always discarding a fixed number of frames.
- The menu says what Face ID's state is rather than a daemon's. *Stop Daemon*, which cut
  `sudo` off in one click without saying so, is replaced by *Restart Face ID*, shown only
  when it is stopped.
- The app is called Mugshot throughout; parts of the interface still said FaceID.

### Fixed

- The engine spoke French to everyone. Enrolment errors, the fallback dialog and the
  Touch ID prompt were hardcoded French strings surfacing in an interface translated into
  eleven languages. The engine now emits stable codes, and its prompts come from the same
  translation table as the app.
- Dragging the sensitivity slider restarted the engine on every increment, leaving a
  dozen processes competing for the same socket. The threshold is applied on release, and
  restarts are serialised.
- The camera picker in Settings was labelled *System camera settings…*: two translation
  keys shared a name and one overwrote the other.
- An environment flag that was set but empty (`FACEID_MODAL=`) counted as enabled.
- Removing the `sudo` integration restored `pam_tid.so` with `sed -i`, which renames the
  file — an operation SIP can refuse on `/etc/pam.d/sudo`, leaving system Touch ID off.
  It is now rewritten in place and validated, as the install path already did.

### Packaging

- `opencv-contrib-python` replaced by `opencv-python-headless`, unused Haar cascades and
  stdlib modules excluded, symbols stripped: 189 → 175 MB installed, 94 → 89 MB to
  download. `packaging/faceid.spec` was regenerated and discarded on every build, so none
  of its settings had ever applied; it is now used as written.

## [1.0.3] - 2026-07-27

### Fixed

- Face ID now actually triggers for `sudo`. On systems whose `/etc/pam.d/sudo` lacks the
  `auth include sudo_local` line, everything installed correctly and was silently ignored:
  `sudo` never read our configuration and simply asked for the password. Apple has shipped
  that include since macOS 14, but it is missing on some machines (reported on 15.6.1).
  Enabling Face ID for sudo now adds it when absent, after backing the file up and
  validating the result.
- The PAM module logs to `LOG_AUTH` at every exit path. The rule is `sufficient`, so any
  failure degrades to the password prompt with no explanation; there is now a trail.
  Inspect with `log show --last 2m --predicate 'eventMessage contains "pam_faceid"'`.

- Unlocking no longer wakes a paired iPhone. macOS exposes it as a Continuity Camera and
  sometimes lists it first, so `sudo` would light up the phone instead of using the
  webcam. The built-in camera is now preferred, and a picker in Settings overrides it.

### Added

- Camera selection in Settings, shown when more than one camera is available. iPhone
  entries are labelled as such.
- `scripts/diagnose.sh` reports which link of the chain is broken: the sudo wiring, the
  module, the enrolment, or the daemon.
- The disk image now contains the usual `Applications` shortcut, and the app warns when
  launched from the image or from outside Applications, where the privileged helper
  cannot survive.
- CI assembles the bundle and drives the real `sudo` PAM stack on macOS 14, 15 and 26.

## [1.0.2] - 2026-07-27

### Fixed

- The app now launches on macOS 14 and 15. Releases 1.0 and 1.0.1 were frozen with a
  Homebrew Python, which builds against the host OS, so every bundled binary required
  macOS 26 while the app advertised 13.0. Releases are now built with the python.org
  CPython framework, as PyInstaller recommends. If you are on macOS 14 or 15, download
  1.0.2 manually: the older build cannot start, so it cannot update itself.

### Changed

- Set macOS 14 as the supported baseline across native builds, packaging, CI, and documentation.
- Reject app bundles containing Mach-O binaries that require a newer macOS release.

### Security

- Reject XPC clients whose signature does not match the helper. Two ad-hoc binaries
  previously compared equal (both report an empty certificate chain), so any ad-hoc
  process could drive the privileged helper in a development build.
- Stop silently ignoring a failed `setCodeSigningRequirement` on the XPC connection.
  Developer ID builds require the app's own team; local builds pin the helper's cdhash.

Thanks to [@reycn](https://github.com/reycn) for reporting and fixing the signature
checks and for adding the deployment-target audit ([#5](https://github.com/Lorenzo-Coslado/macos-faceid/pull/5)).

## [1.0.0] - 2026-07-23

### Added

- Face ID for `sudo` via a PAM module + a user-session daemon (OpenCV YuNet + SFace).
- Native menu bar app (Swift/SwiftUI): guided enrollment, settings, one-click enable.
- Choice panel: Face ID / Touch ID / password.
- Animated "Dynamic Island" HUD during the face scan.
- Localization in 11 languages (follows the system language, English by default).
- Self-contained, signed & notarized `.app`, no external download needed to run it.
- Launch at login via `SMAppService`.

### Security

- The PAM rule is `sufficient`: any failure falls back to the password, no lockout.
- Face embeddings stay local and never leave the machine.

[Unreleased]: https://github.com/hwajin-me/mugshot/compare/v2.0.5...HEAD
[2.0.4]: https://github.com/hwajin-me/mugshot/compare/v2.0.3...v2.0.4
[2.0.3]: https://github.com/hwajin-me/mugshot/compare/v2.0.2...v2.0.3
[2.0.2]: https://github.com/hwajin-me/mugshot/compare/v2.0.1...v2.0.2
[2.0.1]: https://github.com/hwajin-me/mugshot/compare/v2.0.0...v2.0.1
[1.5.3]: https://github.com/hwajin-me/mugshot/compare/v1.5.2...v2.0.0
[1.5.2]: https://github.com/hwajin-me/mugshot/compare/v1.5.1...v1.5.2
[1.5.1]: https://github.com/hwajin-me/mugshot/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/hwajin-me/mugshot/compare/v1.4.3...v1.5.0
[1.4.3]: https://github.com/hwajin-me/mugshot/releases/tag/v1.4.3
[1.4.1]: https://github.com/Lorenzo-Coslado/macos-faceid/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/Lorenzo-Coslado/macos-faceid/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/Lorenzo-Coslado/macos-faceid/compare/v1.3.0...v1.3.1
[1.1.0]: https://github.com/Lorenzo-Coslado/macos-faceid/compare/v1.0.3...v1.1.0
[1.0.3]: https://github.com/Lorenzo-Coslado/macos-faceid/compare/v1.0.2...v1.0.3
[1.0.2]: https://github.com/Lorenzo-Coslado/macos-faceid/compare/v1.0.0...v1.0.2
[1.0.0]: https://github.com/Lorenzo-Coslado/macos-faceid/releases/tag/v1.0.0
