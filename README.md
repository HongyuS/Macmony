# Macmony

Run HarmonyOS 7 PC natively on Apple Silicon Macs running **macOS 27+** via a lightweight 4 KB-page ARM64 Linux microVM, Virtio-GPU Venus hardware graphics, and native Metal presentation.

<p>
  <a href="#features">Features</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#requirements">Requirements</a> ·
  <a href="#building">Building</a> ·
  <a href="#acknowledgements">Acknowledgements</a> ·
  <a href="README.zh.md">简体中文</a>
</p>

---

Macmony runs HUAWEI's desktop HarmonyOS 7 PC (`MateBook Pro`, `HAD-W24`) inside a lightweight `Virtualization.framework` microVM on Apple Silicon. Because Apple Silicon runs 16 KB host pages while HarmonyOS binaries expect 4 KB pages, Macmony boots a minimal 4 KB-page ARM64 Linux 6.12 kernel with a userspace container runtime (`msh`) and custom macOS 27 Virtio/Metal host bridges.

## Features

- **Hardware-accelerated GPU & 120 Hz Metal display**: Virtio-GPU Venus (`VZCustomVirtioDevice` + `VZVirtioSharedMemoryRegion`) backed by `virglrenderer` and **KosmicKrisp** (Vulkan 1.4 on Metal, with runtime-selectable MoltenVK fallback), zero-copy `MTLHeap` scanout, persistent host `VkPipelineCache`, 120 Hz `CAMetalDisplayLink` with VSync phase-lead scheduling, live window auto-resize, true macOS Full Screen, and native hardware cursor overlay.
- **Extended Dynamic Range (EDR) & hardware video decode**: 10-bit/16-bit Display P3 / Rec.2100 HLG & PQ HDR pipeline over `.rgba16Float` Metal layers, paired with macOS VideoToolbox hardware H.264/HEVC decoding and asynchronous zero-copy NV12/P010 `MTLHeap` GPU blits.
- **Native macOS desktop & ecosystem integration**:
  - Live Mac ↔ VM system state sync (`AF_VSOCK` port `5005`): MacBook battery level/charging state, adaptive Wi-Fi / wired Ethernet connectivity, timezone, Dark Mode appearance, and opt-in on-demand Location Services (GNSS HAL).
  - Native 1:1 mouse pointer, MacBook multi-finger trackpad gestures & scroll, CJK IME, bidirectional clipboard, and VirtioFS shared folders (`Docs/Shared`).
  - CoreAudio Virtio-Sound output and opt-in microphone capture.
  - Native macOS 27 USB passthrough (`VZXHCIControllerConfiguration` + `VZUSBPassthroughDevice`) with live FAT32 (including CP936 Chinese filenames), exFAT, and NTFS hot-plug, Safe Eject, and clean unmount on shutdown.
  - Local `.hap` package signing and sideloading directly from macOS, plus VM suspend/resume and APFS sparse disk expansion.
- **Native SwiftUI macOS app**: Control window, dedicated VM display window, 4-tab Settings (`Display`, `Hardware`, `Devices`, `Storage`), English and Simplified Chinese localization, and Developer ID + Hardened Runtime signing support.

## Architecture

| Layer | Directory | Role |
|---|---|---|
| **macOS Host App & VMM** | `macos/` | Swift/Metal macOS 27 `Virtualization.framework` host, custom Virtio-GPU Venus device, 120 Hz Metal display, VideoToolbox decoder, USB passthrough, system sync server, HAP signer, SwiftUI app & CLI |
| **Host `virglrenderer` Venus** | `macos/Vendor/`, `macos/Sources/MacmonyVirgl/` | macOS ARM64 `virglrenderer` build scripts, `MTLHeap` export/import & persistent pipeline cache/QoS patches, Objective-C++ bridge |
| **Guest 4 KB Linux Kernel** | `guest/kernel/` | ARM64 Linux 6.12 (`CONFIG_ARM64_4K_PAGES=y`) config, virtio/USB/filesystem patches, and initramfs |
| **Guest Firmware & Rootfs** | `guest/firmware/` | MateBook Pro HOTA firmware inspector, SHA-256 verifier, native EROFS/ext4 unpacker (`image.cc`), and sparse ext4 rootfs builder |
| **Guest Runtime & VDI Drivers** | `runtime/`, `drivers/`, `guest/runtime/`, `chip/`, `overlay/`, `guest/sideload/` | `msh` HarmonyOS container runtime, Venus Vulkan ICD front-end + SPIR-V sanitizer, `AF_VSOCK` display/cursor/audio/video/input/clipboard/sys-sync/sideload bridges, GNSS HAL, software TEE |

For a deeper overview of the HarmonyOS userspace runtime and graphics translation layer, see [docs/how-it-works.md](docs/how-it-works.md).

## Requirements

- **Apple Silicon Mac** (M1 / M2 / M3 / M4 series) running **macOS 27 or later**
- **Xcode** (macOS 27 SDK) and Homebrew build tools (`meson`, `ninja`, `pkg-config`, `python3`)
- **Vulkan SDK** providing KosmicKrisp (`libkosmickrisp_icd.json`, default) or MoltenVK (`MoltenVK_icd.json`)
- A Linux ARM64 container runtime (such as OrbStack or Docker) for building the guest kernel, musl runtime/drivers, and ext4 rootfs
- At least **30 GiB** of free disk space outside the git repository for firmware downloads and container images

> **Note on USB passthrough signing**: Native `VZUSBPassthroughDevice` passthrough requires a macOS Developer Portal provisioning profile authorizing `com.apple.developer.accessory-access.usb` for `org.macmony.app`. `macos/Makefile` automatically detects and embeds a matching local profile when present and safely omits the entitlement on unprovisioned local builds.

## Building

1. **Build host `virglrenderer` (Venus)**:
   ```bash
   ./macos/Vendor/build_virglrenderer.sh
   ```
   See [macos/Vendor/README.md](macos/Vendor/README.md) for backend and Vulkan SDK options.

2. **Build the macOS app, CLI, and run Swift tests**:
   ```bash
   cd macos
   make app && make test
   ```
   Optional signing & notarization overrides: `MACMONY_CODESIGN_IDENTITY`, `MACMONY_PROVISIONING_PROFILE`, and `make notarize MACMONY_NOTARY_PROFILE=<profile>`.

3. **Build the 4 KB guest Linux kernel & initramfs**:
   See [guest/kernel/README.md](guest/kernel/README.md).

4. **Provision HarmonyOS PC firmware & stage guest runtime/drivers**:
   See [guest/firmware/README.md](guest/firmware/README.md) and [guest/runtime/README.md](guest/runtime/README.md).

## Known Limitations

- **macOS 27+ on Apple Silicon only**: Intel Macs and macOS 26 or earlier are not supported.
- **AppGallery downloads**: AppGallery requires device-bound HUAWEI hardware certificates ([explanation](docs/appgallery.md)). Signing in with a HUAWEI ID works, and `.hap` packages can be sideloaded directly from Macmony.
- **Camera passthrough & rich-media clipboard**: Planned for upcoming updates (plain-text bidirectional clipboard is currently supported).
- **No firmware included**: This repository contains no HUAWEI firmware images; firmware must be downloaded and provisioned locally.

## Contributing & Security

See [CONTRIBUTING.md](CONTRIBUTING.md) ([简体中文](CONTRIBUTING.zh.md)) for contribution guidelines, commit conventions, and pull requests. Please report security issues privately per [SECURITY.md](SECURITY.md).

## Legal & License

Macmony is an independent open-source project and is not affiliated with or endorsed by Huawei or Apple. HarmonyOS, HUAWEI, MateBook, and AppGallery are trademarks of Huawei; macOS, Apple Silicon, Metal, and VideoToolbox are trademarks of Apple Inc.

Licensed under [AGPL-3.0](LICENSE). Third-party components remain under their respective licenses ([THIRD_PARTY.md](THIRD_PARTY.md)).

## Acknowledgements

Macmony is a fork of **[NarYuki/Droidmony](https://github.com/NarYuki/Droidmony)** and builds directly on its HarmonyOS container runtime (`msh`), VDI driver interfaces, HPS frosted-glass Vulkan blur, software TEE, and firmware unpacking foundations. Huge thanks to the Droidmony authors and contributors, as well as [iDroid](https://github.com/tiann/iDroid), [Mesa](https://mesa3d.org/) (Venus, Zink, KosmicKrisp), and [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer).
