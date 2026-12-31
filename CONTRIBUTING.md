# Contributing

[简体中文](CONTRIBUTING.zh.md)

English and Simplified Chinese are welcome in issues, pull requests, and discussions.

| You have | Where |
|---|---|
| a bug | [Issue: Bug report](https://github.com/HongyuS/Macmony/issues/new?template=1-bug.yml), with diagnostics or logs |
| a feature request | [Issue: Feature request](https://github.com/HongyuS/Macmony/issues/new?template=2-request.yml) |
| a question | [Discussions](https://github.com/HongyuS/Macmony/discussions) |
| a security vulnerability | [Report in private](SECURITY.md) |

## Issue triage

1. **`needs triage`**: not yet reviewed.
2. **`needs info`**: more details or diagnostics are needed. Replying removes the label; inactive issues may be closed and can be reopened at any time.
3. **`confirmed`**: reproduced or accepted, tagged with an `area:` label (`macos`, `guest`, `runtime`, `drivers`, `security chip`, `build`, or `documentation`).
4. Closed once fixed, or closed as **`duplicate`**, **`wontfix`** (with explanation), or **`HarmonyOS`** (behavior inherent to HarmonyOS itself or requiring Huawei hardware).

## Pull requests

- **Larger changes**: open an issue or discussion first to align on design before investing significant effort. Small bug fixes and doc improvements can be submitted directly.
- **Building & architecture**: see [README.md](README.md#building-and-packaging) for build instructions and [docs/how-it-works.md](docs/how-it-works.md) for how the host microVM, Virtio-GPU Venus, guest runtime, and VDI drivers fit together.
- **One topic per pull request**: describe what changed, why, and the Mac / macOS / HarmonyOS PC environment where it was tested (or state clearly if only unit tests were run).
- **Target platform**: Macmony targets **macOS 27+ on Apple Silicon (ARM64)** exclusively and HarmonyOS 7 PC (`MateBook Pro`, `HAD-W24`).
- **Tests**:
  - Host Swift changes belong in `macos/Sources/` with unit tests under `macos/Tests/` (`cd macos && make test`).
  - Verify `cd macos && make app` builds cleanly with zero compiler warnings and valid code signing.
  - Guest runtime, driver, and firmware changes should include or update matching C/C++ or Python tests where applicable.
- **Localization**: user-facing strings in `MacmonyApp` live in `macos/Sources/MacmonyApp/Resources/en.lproj/Localizable.strings` and `zh-Hans.lproj/Localizable.strings`, never hardcoded in Swift views. Both files must maintain 100% key and format-specifier parity (enforced by the unit test suite).
- **Preserve user containers**: never break existing user `rootfs.ext4` images or container data. Runtime updates to existing containers should go through the non-destructive runtime upgrade path (`MaintenanceVMRunner.upgradeRuntime`).

## What cannot be accepted

- Proprietary HUAWEI firmware files, images, system binaries, keys, or decompiled code. Behavioral descriptions and clean-room implementations are welcome.
- Code whose license is incompatible with [AGPL-3.0](LICENSE). Compatible third-party code or libraries must be documented in [THIRD_PARTY.md](THIRD_PARTY.md) and `macos/Sources/MacmonyApp/Resources/Licenses/manifest.json`.
- Keys or certificates extracted from genuine Huawei hardware, or forged Huawei certificates.

All contributions are licensed under [AGPL-3.0](LICENSE). Please also follow the [Code of Conduct](CODE_OF_CONDUCT.md).
