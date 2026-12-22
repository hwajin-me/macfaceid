# Contributing to Mugshot

Keep pull requests focused, and follow the [Code of Conduct](CODE_OF_CONDUCT.md).
Check authentication and privacy claims against the [threat model](SECURITY.md).

## Project layout

| Path | What |
|------|------|
| `engine/` | Swift engine: daemon, enrollment, Core ML YuNet + SFace |
| `menubar/` | Swift/SwiftUI menu bar app |
| `helpers/` | Native helpers: notch HUD, gaze check |
| `pam/` | The `pam_faceid` PAM module (C) |
| `authplugin/` | Authorization plug-in for administrator dialogs (C) |
| `ctktoken/` | Smart-card extension (CryptoTokenKit) |
| `helpertool/`, `installer/` | Privileged helper and `mugshotctl` |
| `scripts/` | Build, packaging, release |
| `packaging/` | Native engine and app entitlements for the self-contained app |

## Pull requests

- Check the [CI workflow](.github/workflows/ci.yml) for native tests and the macOS bundle and installer checks.
- Match the surrounding code style.
- Update [Unreleased](CHANGELOG.md#unreleased) for user-facing changes. For UI changes, update the [usage guide](docs/usage.md) and [screenshots](docs/VISUALS.md).

## Reporting bugs / ideas

Use the issue templates. For anything security-sensitive, see [SECURITY.md](SECURITY.md).
