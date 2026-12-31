# How Macmony Works

Macmony runs HUAWEI's desktop HarmonyOS 7 PC (`MateBook Pro`, `HAD-W24`) on Apple Silicon Macs running **macOS 27+** by combining a lightweight 4 KB-page ARM64 Linux microVM (`Virtualization.framework`), a userspace HarmonyOS container runtime (`msh`, forked from [NarYuki/Droidmony](https://github.com/NarYuki/Droidmony)), Virtio-GPU Venus hardware graphics acceleration, and native macOS Metal / VideoToolbox / CoreAudio / USB host bridges.

## Why a 4 KB-Page ARM64 Linux MicroVM?

Apple Silicon macOS runs with a **16 KB** host page size, whereas HarmonyOS ARM64 binaries and memory allocators assume **4 KB** pages and Linux kernel primitives (`memfd`, `seccomp`, `cgroup v2`, `AF_VSOCK`, `ext4` case-sensitivity). Macmony therefore boots a minimal, custom-configured **ARM64 Linux 6.12** guest kernel compiled with `CONFIG_ARM64_4K_PAGES=y` inside Apple's `Virtualization.framework`. The microVM adds near-zero CPU overhead on Apple Silicon while providing clean hardware hypervisor isolation between HarmonyOS and macOS.

## Architecture Overview

| Layer | Location | Role |
|---|---|---|
| **macOS Host App & VMM** | `macos/Sources/MacmonyVMM/`, `MacmonyApp/` | `VZVirtualMachine` lifecycle, Virtio-blk (`rootfs.ext4`), VirtioFS (`Docs/Shared`), NAT networking, Virtio-Sound, native XHCI USB passthrough, `AF_VSOCK` service multiplexers, SwiftUI app & `macmony-cli` |
| **Virtio-GPU Venus Host** | `macos/Sources/MacmonyGPU/`, `MacmonyVirgl/`, `macos/Vendor/` | macOS 27 `VZCustomVirtioDevice` + `VZVirtioSharedMemoryRegion` BAR4 shared memory, in-process `virglrenderer` Venus backed by **KosmicKrisp** (primary Vulkan 1.4 on Metal) or **MoltenVK** (fallback) |
| **120 Hz Metal Display & Input** | `macos/Sources/MacmonyDisplay/` | Off-main-thread 120 Hz `CAMetalDisplayLink` renderer, 6-slot GPU snapshot ring with `MTLEvent` sync, EDR/HDR `.rgba16Float` presentation, hardware cursor overlay, 1:1 mouse/trackpad/IME/clipboard forwarding |
| **Hardware Video & Camera** | `macos/Sources/MacmonyVideo/`, `MacmonyVMM/CameraServer.swift` | macOS VideoToolbox H.264/HEVC decode (with zero-copy NV12/P010 `MTLHeap` GPU blits) & encode, lazy on-demand AVFoundation webcam passthrough |
| **Guest 4 KB Linux Kernel** | `guest/kernel/` | ARM64 Linux 6.12 (`CONFIG_ARM64_4K_PAGES=y`) with 16 KiB virtio-gpu blob alignment, virtio-snd buffer headroom, and high-priority virtio workqueue patches; boot & maintenance initramfs images |
| **Firmware & Maintenance VM** | `guest/firmware/`, `MaintenanceVMRunner.swift` | Official MateBook Pro HOTA download or local `update_full_base.zip` inspection, SHA-256 verification, native EROFS/ext4 unpacker (`image.cc`), zero-Docker offline rootfs provisioning, runtime/firmware upgrades, disk expansion/repair/TRIM |
| **HarmonyOS Userspace Runtime** | `runtime/` | `msh` ELF loader (`main.cc`), libc syscall rewriting + seccomp fallback (`entry.S`, `sys.cc`, `filter.cc`), userspace Binder IPC (`binder.cc`), virtual `/dev`/`/proc`/SELinux (`dev.cc`), network/netlink bridge (`net.cc`) |
| **Guest VDI Drivers & Daemons** | `drivers/`, `guest/runtime/`, `overlay/` | HarmonyOS Vulkan front-end ICD (`vulkan.msh.so`), Mesa Venus + Zink (`libvulkan_virtio.so`, EGL/GLES), `AF_VSOCK` display composer, audio, video codec, camera, Wi-Fi, GNSS, input, clipboard, system sync, and sideload daemons |
| **Software Security Chip** | `chip/` | Software HUKS keystore, PIN/UserAuth HDI services, and minimal TEE shim (`libteec.so`) stored under `/root/dev/msh_tee/` |

---

## Inside the Guest: `msh` Container Runtime

Built on the container model pioneered by [iDroid](https://github.com/tiann/iDroid) and [Droidmony](https://github.com/NarYuki/Droidmony), `msh` runs HarmonyOS's native ARM64 ELF binaries directly as guest Linux processes without modifying HarmonyOS's userspace binaries beyond targeted libc syscall hooks:

- **Program Launch & Syscall Interception (`runtime/main.cc`, `entry.S`, `sys.cc`, `filter.cc`)**: `msh` maps the target binary and HarmonyOS musl C library, rewrites intercepted syscall sites in libc to enter the runtime directly with minimal overhead, and installs a `seccomp` filter so any direct syscall outside libc is still handled cleanly.
- **Userspace Binder (`runtime/binder.cc`)**: Implements HarmonyOS's service manager and cross-process Binder IPC using shared memory rings, futexes, and Unix file-descriptor passing, monitored by the helper daemon (`msh -d`) for process death notifications.
- **Mount Sandboxes & SELinux Emulation (`runtime/sys.cc`, `dev.cc`)**: Maintains per-process mount tables so HarmonyOS applications see their expected sandbox paths, stores SELinux context hashes in `user.msh.sehash` extended attributes to avoid expensive relabeling on every boot, and emulates HarmonyOS-specific device nodes.
- **Dual-Slice Background Throttling (`guest/runtime/macmony-boot.sh`)**: Places background HarmonyOS daemons into two `cgroup v2` slices so desktop rendering and input remain responsive:
  - `bg-throttle` (30% of 1 vCPU): functional data, media library, cloud, and file-access services.
  - `bg-ai-throttle` (5% of 1 vCPU, low weight): NPU-less AI classifiers, semantic indexers, analytics, and file-monitor loops that would otherwise spin continuously on CPU-only inference or unsupported filesystem ioctls over VirtioFS.
  - On graceful shutdown, both cgroups are uncapped and terminated cleanly so `/mnt/rootfs` unmounts without `EBUSY` and leaves `rootfs.ext4` clean (`e2fsck` zero errors).

---

## Graphics Pipeline: Virtio-GPU Venus, KosmicKrisp & 120 Hz Metal

Macmony delivers hardware-accelerated Vulkan 1.4, OpenGL ES (via Mesa Zink), and 120 Hz ProMotion/EDR display output without copying full framebuffers over the CPU:

1. **Virtio-GPU Venus Transport**: `macos/Sources/MacmonyGPU/` implements a custom Virtio-GPU PCI device using macOS 27's `VZCustomVirtioDevice` and a 4 GiB (configurable) `VZVirtioSharedMemoryRegion` BAR4 aperture. Guest Vulkan commands from Mesa's `libvulkan_virtio.so` travel over Virtio-GPU Venus to `libvirglrenderer.1.dylib` running in-process on the macOS host.
2. **Host Vulkan-on-Metal Backends**: `Macmony.app` bundles self-contained, `arm64`-thinned `libvulkan.1.dylib`, **KosmicKrisp** (`libvulkan_kosmickrisp.dylib`, primary Vulkan 1.4 driver on Metal), and **MoltenVK** (`libMoltenVK.dylib`, runtime-selectable fallback), along with a persistent host `VkPipelineCache`.
3. **HarmonyOS Vulkan Front-End (`drivers/vulkan/icd.cc`)**: Wraps the guest Venus ICD as `vulkan.msh.so` to translate HarmonyOS-specific Vulkan extensions:
   - Imports `OH_NativeBuffer` surfaces and compressed ASTC `VkBuffer` blobs (used by HarmonyOS Photos and system apps), handling host-visible shadow uploads when direct DMA-BUF import is unavailable.
   - Implements Huawei's HPS frosted-glass blur (`drivers/vulkan/blur.h`) with Vulkan compute/render passes and descriptor/push-constant preservation.
   - Sanitizes HarmonyOS SPIR-V shaders for Metal/KosmicKrisp compatibility and normalizes depth/YUV (`P010` → `G16_B16R16`) formats.
4. **Zero-Copy `MTLHeap` Scanout & 120 Hz Metal Presentation**:
   - Patched `virglrenderer` (`macos/Vendor/patches/`) exports guest scanout resources directly as Metal `MTLHeap` / `MTLTexture` handles.
   - Guest `drivers/display/composer.cc` sends lightweight `MDISP_SHOW_RESOURCE` frame descriptors and hardware cursor updates (`MDISP_CURSOR`) over `AF_VSOCK`.
   - `MetalDisplayRenderer` (`macos/Sources/MacmonyDisplay/DisplayWindowController.swift`) copies the scanout into a 6-slot host-private GPU snapshot ring synchronized with `MTLEvent` (defers `MDISP_DONE` asynchronously so guest swapchain reuse never races host presentation) and presents via an off-main-thread `CAMetalDisplayLink` with VSync phase-lead scheduling.
   - When EDR is enabled, the `CAMetalLayer` renders in `.rgba16Float` `extendedLinearDisplayP3`, decoding HarmonyOS SDR gain (`SDRBrightnessRatio`), Display P3, Rec.2100 HLG, and ST 2084 PQ into native macOS XDR headroom.

---

## Media, Input, Devices & Ecosystem Integration

- **Hardware Video (`drivers/video/omx.cc`, `macos/Sources/MacmonyVideo/`)**: Bridges HarmonyOS OpenMAX / AVCodec requests over `AF_VSOCK` to Apple's **VideoToolbox** for hardware H.264/HEVC decoding (with asynchronous zero-copy NV12/P010 `MTLHeap` GPU blits directly into guest textures) and hardware H.264/HEVC encoding for Camera Video mode and Screen Recorder.
- **Audio & Camera**: Output and opt-in microphone input use native macOS CoreAudio via `VZVirtioSoundDeviceConfiguration`. Webcam passthrough (`MCAM`) uses a strictly lazy `AVFoundation` backend—hardware capture starts only while a guest app actively streams video.
- **Mouse, Trackpad, Keyboard & Clipboard**:
  - Absolute 1:1 mouse coordinates, scroll, and keyboard events flow over `AF_VSOCK` to `macmony_inputd`.
  - Indirect MacBook multi-touch gestures route through `IndirectTouchpadRouter`, which gates 2-finger touchpad evdev activation behind a 2.0 mm motion threshold (above HarmonyOS `libinput`'s 1.3 mm tap threshold) so stationary 2-finger clicks never trigger duplicate `BTN_RIGHT` events, while 2-finger scroll/pinch and 3+/4-finger gestures stay smooth.
  - CJK IME text commits and bidirectional plain text / PNG image / HTML clipboard sync run over the `MCLP` v2 protocol.
- **System State Sync (`AF_VSOCK` port `5005`)**: `HostSystemMonitorHub` synchronizes MacBook battery & charging state (`IOKit.ps`), adaptive Wi-Fi/Ethernet metadata (`NWPathMonitor` + `CoreWLAN`), IANA timezone, Light/Dark appearance, opt-in on-demand `CoreLocation` fixes (for the guest GNSS HAL), and graceful shutdown commands.
- **Shared Folders & USB Passthrough**: Host shared folders mount via `VZVirtioFileSystemDeviceConfiguration` into HarmonyOS `Docs/Shared`. Native macOS 27 USB passthrough (`VZXHCIControllerConfiguration` + `VZUSBPassthroughDevice`) supports hot-plugging FAT32 (including CP936 Chinese filenames), exFAT, and NTFS drives with Safe Eject and clean unmount on shutdown.

---

## Provisioning, Sideloading & Emulation Boundaries

- **Zero-Docker Maintenance MicroVM (`MaintenanceVMRunner.swift`)**: First-run firmware provisioning, transactional HarmonyOS firmware upgrades, non-destructive guest runtime upgrades, ext4 disk expansion, filesystem repair (`e2fsck`), and sparse block reclamation (`fstrim`) all run inside a short-lived maintenance microVM (`maintenance-initramfs.cpio.gz` with static `busybox` + `e2fsprogs` + `image.cc`), preserving user data in `/root/data`.
- **Local `.hap` / `.hsp` Sideloading (`macos/Sources/MacmonySideload/`)**: `HAPSigner.swift` signs unsigned packages locally using Apple `CryptoKit` (ECDSA P-256 + SHA-256, HAP v3 signature blocks with 4 KB alignment and fs-verity Merkle trees) and installs its per-host Root CA into the guest trust store before invoking `bm install`.
- **Software Security Chip & AppGallery**: `chip/` provides a software HUKS keystore and minimal TEE shim signed by a local `msh software attestation (not a Huawei device)` CA. Because it cannot produce factory-provisioned Huawei hardware attestation certificates or run Huawei's `codeProtect` kernel/TEE bytecode decryption, official AppGallery downloads are not supported (see [Why AppGallery cannot download apps](appgallery.md)). Signing in with a HUAWEI ID works, and unencrypted `.hap` / `.hsp` packages install directly from macOS or Finder.
