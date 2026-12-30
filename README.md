# Macmony

Run HarmonyOS 7 PC natively on Apple Silicon Macs running **macOS 27+** via a lightweight 4 KB-page ARM64 Linux microVM, Virtio-GPU Venus hardware graphics, and native Metal presentation.

<p>
  <a href="#features">Features</a> ·
  <a href="#getting-started">Getting Started</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#building-and-packaging">Building &amp; Packaging</a> ·
  <a href="#acknowledgements">Acknowledgements</a> ·
  <a href="README.zh.md">简体中文</a>
</p>

---

Macmony runs HUAWEI's desktop HarmonyOS 7 PC (`MateBook Pro`, `HAD-W24`) inside a lightweight `Virtualization.framework` microVM on Apple Silicon. Because Apple Silicon runs 16 KB host pages while HarmonyOS binaries expect 4 KB pages, Macmony boots a minimal 4 KB-page ARM64 Linux 6.12 kernel with a userspace container runtime (`msh`) and native macOS 27 Virtio/Metal host bridges.

## Features

- **Self-contained macOS `.app` bundle**: Packages `virglrenderer`, `arm64`-thinned Khronos Vulkan Loader (`libvulkan.1.dylib`), **KosmicKrisp** (primary Vulkan 1.4 on Metal), **MoltenVK** (runtime-selectable fallback), self-contained Vulkan ICD manifests, and optional bundled guest runtime (`GuestRuntime/`) so end users do not need Xcode, Homebrew, Vulkan SDK, or Docker installed.
- **Hardware-accelerated GPU & 120 Hz Metal display**: Virtio-GPU Venus (`VZCustomVirtioDevice` + `VZVirtioSharedMemoryRegion`), zero-copy `MTLHeap` scanout, persistent host `VkPipelineCache`, 120 Hz `CAMetalDisplayLink` with VSync phase-lead scheduling, Retina HiDPI scaling, live window auto-resize, true macOS Full Screen, and native hardware cursor overlay.
- **Extended Dynamic Range (EDR) & hardware video decode**: 10-bit/16-bit Display P3 / Rec.2100 HLG & PQ HDR pipeline over `.rgba16Float` Metal layers, paired with macOS VideoToolbox hardware H.264/HEVC decoding and asynchronous zero-copy NV12/P010 `MTLHeap` GPU blits.
- **Native macOS desktop & ecosystem integration**:
  - Live Mac ↔ VM system state sync (`AF_VSOCK` port `5005`): MacBook battery level/charging state, adaptive Wi-Fi / wired Ethernet connectivity, timezone, Dark Mode appearance, and opt-in on-demand Location Services (GNSS HAL).
  - Native 1:1 mouse pointer, MacBook multi-finger trackpad gestures & scroll, CJK IME, bidirectional text/PNG/HTML clipboard, and VirtioFS shared folders (`Docs/Shared`).
  - CoreAudio Virtio-Sound output, opt-in microphone capture, and on-demand macOS webcam passthrough.
  - Native macOS 27 USB passthrough (`VZXHCIControllerConfiguration` + `VZUSBPassthroughDevice`) with live FAT32 (including CP936 Chinese filenames), exFAT, and NTFS hot-plug, Safe Eject, and clean unmount on shutdown.
  - Local `.hap` / `.hsp` package signing and sideloading directly from macOS or Finder (`Open With Macmony`), plus VM pause/resume and APFS sparse disk expansion & repair.
- **Guided First-Run Setup & Native SwiftUI App**: Guided first-run firmware onboarding (official MateBook Pro HOTA download or local `update_full_base.zip` import), automatic guest runtime staging without Docker, hardware-adaptive defaults, live boot/shutdown progress overlays, 4-tab Settings (`Display`, `Hardware`, `Devices`, `Storage`), English and Simplified Chinese localization, and an in-app **Open-Source Licenses…** viewer.

## Getting Started

1. **Install Macmony**: Open `Macmony.dmg` and drag `Macmony.app` into `/Applications` (or build locally with `make app` / `make dmg`).
2. **First-Run Firmware Onboarding**:
   - Macmony includes **no** proprietary HUAWEI firmware.
   - On first launch, the setup assistant offers two equal provisioning flows:
     - **Download Official MateBook Pro (`HAD-W24`, `7.0.0.105 SP10`) HOTA Firmware** directly from official Huawei servers (~11.1 GiB download, with optional custom official HOTA URL and automatic archive cleanup after setup).
     - **Import Local Firmware Package (`update_full_base.zip`)** via file picker or drag-and-drop (matching the upstream firmware import workflow).
   - Setup verifies partition SHA-256 checksums, formats a sparse case-sensitive ext4 disk inside an isolated Linux maintenance microVM (zero Docker required), unpacks HarmonyOS, and installs Macmony's drivers and graphics stack. Plan for ~25 GiB peak free disk space during initial setup (~13 GiB after cleaning up the firmware archive).
3. **Sideloading `.hap` / `.hsp` Apps**: Once HarmonyOS PC is running, double-click or right-click → **Open With → Macmony** on any `.hap` / `.hsp` file in Finder, or use **VM → Install App…** (`⌘⇧I`).

## Architecture

| Layer | Directory | Role |
|---|---|---|
| **macOS Host App & VMM** | `macos/` | Swift/Metal macOS 27 `Virtualization.framework` host, custom Virtio-GPU Venus device, 120 Hz Metal display, VideoToolbox decoder, webcam/audio/USB passthrough, system sync server, HAP signer, SwiftUI app & CLI |
| **Host `virglrenderer` Venus** | `macos/Vendor/`, `macos/Sources/MacmonyVirgl/` | macOS ARM64 `virglrenderer` build script (relocatable `@rpath` / `@loader_path`), `MTLHeap` export/import & persistent pipeline cache/QoS patches, Objective-C++ bridge with bundle-first Vulkan/ICD discovery |
| **Guest 4 KB Linux Kernel & Maintenance** | `guest/kernel/` | ARM64 Linux 6.12 (`CONFIG_ARM64_4K_PAGES=y`) config, virtio/USB/filesystem patches, boot initramfs, and zero-Docker maintenance initramfs |
| **Guest Firmware & Rootfs** | `guest/firmware/` | MateBook Pro HOTA firmware inspector, SHA-256 verifier, native EROFS/ext4 unpacker (`image.cc`), and sparse ext4 rootfs tooling |
| **Guest Runtime & VDI Drivers** | `runtime/`, `drivers/`, `guest/runtime/`, `chip/`, `overlay/`, `guest/sideload/` | `msh` HarmonyOS container runtime, Venus Vulkan ICD front-end + SPIR-V sanitizer, `AF_VSOCK` display/cursor/audio/video/camera/input/clipboard/sys-sync/sideload bridges, GNSS HAL, software TEE |

For a deeper overview of the HarmonyOS userspace runtime and graphics translation layer, see [docs/how-it-works.md](docs/how-it-works.md).

## Requirements

- **End users (running a packaged `Macmony.app` / `Macmony.dmg`)**:
  - **Apple Silicon Mac** (M1 / M2 / M3 / M4 series) running **macOS 27 or later**
  - At least **25–30 GiB** of free disk space for initial HarmonyOS PC firmware setup (~13 GiB steady-state after removing the downloaded `.zip`)
- **Building from source**:
  - **Xcode** (macOS 27 SDK) and Homebrew build tools (`meson`, `ninja`, `pkg-config`, `python3`)
  - **Vulkan SDK** providing `libvulkan.1.dylib`, KosmicKrisp (`libvulkan_kosmickrisp.dylib`), and MoltenVK (`libMoltenVK.dylib`) for bundling into `Macmony.app`
  - A Linux ARM64 container runtime (such as OrbStack or Docker) only when rebuilding the guest Linux kernel, initramfs, musl runtime/drivers, or Mesa payload

> **USB Passthrough Provisioning Profile**: Native `VZUSBPassthroughDevice` passthrough requires a macOS Developer Portal provisioning profile authorizing `com.apple.developer.accessory-access.usb` for `org.macmony.app` (and signing with a matching Developer ID or Apple Development certificate). During `make app`, `macos/Makefile` automatically detects and embeds a matching local `.provisionprofile` (or an explicit `MACMONY_PROVISIONING_PROFILE=/path/to/profile.provisionprofile`). When no matching profile is installed—or on ad-hoc builds—the entitlement is automatically omitted so `Macmony.app` launches cleanly without AMFI termination, and all other features work normally with USB passthrough disabled.

## Building and Packaging

1. **Build host `virglrenderer` (Venus)**:
   ```bash
   ./macos/Vendor/build_virglrenderer.sh
   ```
   Installs a relocatable `@rpath/libvirglrenderer.1.dylib` (with `@loader_path` rpath) into `macos/.build/vendor/virglrenderer/lib/`. See [macos/Vendor/README.md](macos/Vendor/README.md) for details.

2. **Build the self-contained `.app`, run tests, and package a local `.dmg`**:
   ```bash
   cd macos
   make app && make test && make dmg
   ```
   - `make app` builds `MacmonyApp` and `macmony-cli`, bundles `arm64`-thinned `libvirglrenderer.1.dylib`, `libvulkan.1.dylib`, `libvulkan_kosmickrisp.dylib`, and `libMoltenVK.dylib` into `Contents/Frameworks/` (scrubbing all non-portable build/SDK paths), writes self-contained ICD manifests under `Contents/Resources/vulkan/icd.d/`, embeds `AppIcon.icns`, `.hap`/`.hsp` document types, and `Contents/Resources/Licenses/`, and signs every nested binary with Hardened Runtime.
   - To bundle a prebuilt guest kernel, initramfs, maintenance initramfs, and guest payload inside `Contents/Resources/GuestRuntime/`, set `MACMONY_GUEST_RUNTIME_DIR=/path/to/GuestRuntime` (or stage it at `macos/.build/vendor/guest-runtime`) before running `make app` or `make dmg`.
   - `make dmg` creates a clean signed `Macmony.dmg` containing `Macmony.app` and an `Applications` symlink.
   - Optional overrides: `MACMONY_BUNDLE_ID`, `MACMONY_CODESIGN_IDENTITY`, `MACMONY_PROVISIONING_PROFILE`, `MACMONY_VULKAN_LIB_DIR`, `MACMONY_VIRGL_LIB`, `MACMONY_GUEST_RUNTIME_DIR`, `MACMONY_CODESIGN_OFFLINE=1`.

3. **Local Apple Notarization (`.app` and `.dmg`)**:
   Because hosted macOS runners are limited, release signing and notarization are designed to run directly on a local Developer ID Mac:
   ```bash
   # One-time keychain setup for notarytool:
   xcrun notarytool store-credentials "macmony-notary" \
     --apple-id "<apple-id>" --team-id "<team-id>" --password "<app-specific-password>"

   # Notarize and staple Macmony.app only:
   cd macos && make notarize MACMONY_NOTARY_PROFILE=macmony-notary

   # Notarize and staple both Macmony.app and Macmony.dmg (app is stapled before DMG creation):
   cd macos && make notarize-dmg MACMONY_NOTARY_PROFILE=macmony-notary
   ```

4. **Rebuild guest Linux kernel, initramfs, and runtime payload (optional for developers)**:
   See [guest/kernel/README.md](guest/kernel/README.md), [guest/firmware/README.md](guest/firmware/README.md), and [guest/runtime/README.md](guest/runtime/README.md).

## Known Limitations

- **macOS 27+ on Apple Silicon only**: Intel Macs and macOS 26 or earlier are not supported.
- **AppGallery downloads**: AppGallery requires device-bound HUAWEI hardware certificates ([explanation](docs/appgallery.md)). Signing in with a HUAWEI ID works, and `.hap` / `.hsp` packages can be sideloaded directly from Macmony or Finder.
- **No firmware included**: This repository and distributed `Macmony.app` / `Macmony.dmg` builds contain no HUAWEI firmware images; firmware is downloaded or imported locally on the user's Mac.

## Contributing & Security

See [CONTRIBUTING.md](CONTRIBUTING.md) ([简体中文](CONTRIBUTING.zh.md)) for contribution guidelines, commit conventions, and pull requests. Please report security issues privately per [SECURITY.md](SECURITY.md).

## Legal & License

Macmony is an independent open-source project and is not affiliated with or endorsed by Huawei or Apple. HarmonyOS, HUAWEI, MateBook, and AppGallery are trademarks of Huawei; macOS, Apple Silicon, Metal, and VideoToolbox are trademarks of Apple Inc.

Licensed under [AGPL-3.0](LICENSE). All bundled and built third-party open-source components—including the Linux kernel, BusyBox, e2fsprogs, Mesa/KosmicKrisp, virglrenderer, Vulkan-Loader, MoltenVK, OpenHarmony headers/drivers, LLVM `libc++`, musl, zlib, zstd, and OpenSSL—remain under their respective licenses, documented in [THIRD_PARTY.md](THIRD_PARTY.md) and bundled verbatim inside `Macmony.app` (viewable via **Macmony › Open-Source Licenses…**).

## Acknowledgements

Macmony is a fork of **[NarYuki/Droidmony](https://github.com/NarYuki/Droidmony)** and builds directly on its HarmonyOS container runtime (`msh`), VDI driver interfaces, HPS frosted-glass Vulkan blur, software TEE, and firmware unpacking foundations. Huge thanks to the Droidmony authors and contributors, as well as [iDroid](https://github.com/tiann/iDroid), [Mesa](https://mesa3d.org/) (Venus, Zink, KosmicKrisp), and [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer).
