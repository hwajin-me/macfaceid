# Contributing to FaceID

Thanks for your interest! This is a small, fun project, contributions are welcome.

## Ground rules

- Be kind. See the [Code of Conduct](CODE_OF_CONDUCT.md).
- Keep it honest: this is **not** a security product. Don't add claims that suggest
  it is (see the security note in the README).
- One focused change per pull request.

## Dev setup

Requirements: macOS 14 or later (Apple Silicon), Xcode Command Line Tools.

```bash
git clone https://github.com/Lorenzo-Coslado/macos-faceid.git
cd macos-faceid
bash scripts/setup.sh && bash scripts/build-app.sh   # native engine, Core ML models, dev package
```

### Building a release

The Swift engine and Core ML models are compiled with Xcode tools.
Use `bash scripts/build-standalone.sh` for a self-contained app.

`scripts/check-macos-compat.sh` runs at the end of every build and fails if any bundled
Mach-O requires a newer macOS than the baseline in `scripts/macos-target.sh`.

Run `bash tests/native/run-all.sh` for the native regression suite. Signing integration
checks require an explicit `MUGSHOT_TEST_REAL_SIGNING=1` and a configured identity.

Useful commands:

```bash
FACEID_MODELS_DIR="$PWD/build/models" build/faceid/faceid selftest      # recognition pipeline sanity check
build/faceid/faceid diag          # live camera + score diagnostics
bash scripts/build-helpers.sh              # rebuild the Swift helpers
make -C pam                                # rebuild the PAM module
bash scripts/build-app.sh                  # rebuild & install the dev app
```

## Project layout

| Path | What |
|------|------|
| `engine/` | Swift engine: daemon, enrollment, Core ML YuNet + SFace |
| `menubar/` | Swift/SwiftUI menu bar app |
| `helpers/` | Native helpers: Touch ID, choice panel, Dynamic Island HUD |
| `pam/` | The `pam_faceid` PAM module (C) |
| `scripts/` | Build, packaging, install/uninstall |
| `packaging/` | Native engine and app entitlements for the self-contained app |

## Pull requests

- Make sure `faceid.selftest` passes and the app compiles (CI checks both).
- Match the surrounding code style; comments in the code are in French, that's fine.
- Update the `CHANGELOG.md` under **Unreleased** if the change is user-facing.

## Reporting bugs / ideas

Use the issue templates. For anything security-sensitive, see [SECURITY.md](SECURITY.md).
