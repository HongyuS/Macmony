# Third-Party Software Notices and Licenses

Macmony (`Macmony.app`, `macmony-cli`, guest `msh` runtime, VDI drivers, and host/guest build tooling) is licensed under the **GNU Affero General Public License v3.0** (see [LICENSE](LICENSE)). The application packages, builds from, and interoperates with the following open-source projects, each governed by its respective license. Full verbatim license texts are bundled inside `Macmony.app` under `Contents/Resources/Licenses/` (source copy in [`macos/Sources/MacmonyApp/Resources/Licenses/`](macos/Sources/MacmonyApp/Resources/Licenses/)) and viewable in the app via **Macmony › Open-Source Licenses…**.

---

## Droidmony (Upstream Foundation)

- **Source**: <https://github.com/NarYuki/Droidmony>
- **License**: GNU Affero General Public License v3.0 ([`AGPL-3.0.txt`](macos/Sources/MacmonyApp/Resources/Licenses/AGPL-3.0.txt))
- **Usage**: Macmony is a fork of Droidmony and builds on its HarmonyOS container runtime (`runtime/`), VDI driver foundations (`drivers/`), software security chip glue (`chip/`), HPS frosted-glass Vulkan blur, and native EROFS/ext4 firmware image unpacker (`guest/firmware/image.cc`).

---

## Linux Kernel (`6.12.123`)

- **Source**: <https://www.kernel.org/> (pinned version `6.12.123` in [`guest/kernel/build.sh`](guest/kernel/build.sh))
- **License**: GNU General Public License v2.0 only (with the Linux syscall note; [`GPL-2.0.txt`](macos/Sources/MacmonyApp/Resources/Licenses/GPL-2.0.txt))
- **Usage & Compliance**:
  - Compiled natively as a 4 KB-page ARM64 guest kernel (`CONFIG_ARM64_4K_PAGES=y`) with Macmony virtio-gpu 16 KiB blob alignment, virtio-snd buffer headroom, and high-priority virtio workqueue patches (`guest/kernel/patches/`).
  - Bundled inside `Contents/Resources/GuestRuntime/Image` and booted inside an isolated `Virtualization.framework` microVM; communicates with the macOS host solely via standard Virtio PCI / `AF_VSOCK` / VirtioFS interfaces.
  - Corresponding kernel configuration (`guest/kernel/macmony_arm64_4k.config`), patch series (`guest/kernel/patches/`), and reproducible container build scripts (`guest/kernel/build.sh`, `guest/kernel/Dockerfile`) are published in the Macmony repository under every release tag.

---

## BusyBox & e2fsprogs

- **Sources**:
  - BusyBox: <https://busybox.net/>
  - e2fsprogs (`mke2fs`, `e2fsck`, `resize2fs`): <https://e2fsprogs.sourceforge.net/>
- **License**: GNU General Public License v2.0 ([`GPL-2.0.txt`](macos/Sources/MacmonyApp/Resources/Licenses/GPL-2.0.txt))
- **Usage & Compliance**:
  - Static ARM64 `busybox` provides the guest initramfs shell and basic POSIX utilities in `initramfs.cpio.gz` and `maintenance-initramfs.cpio.gz`.
  - Static ARM64 `e2fsprogs` binaries (`mke2fs`, `e2fsck`, `resize2fs`) are bundled inside `maintenance-initramfs.cpio.gz` to perform self-contained ext4 rootfs formatting, online-free disk expansion, and filesystem verification/repair inside the Maintenance MicroVM without requiring Docker or host Linux tools.

---

## Mesa (Venus, Zink, EGL/GLES, Lavapipe) & KosmicKrisp

- **Sources**:
  - Mesa (`27.0.0-devel`, pinned commit `3942883ac0861246d0e275082177530b51612afc` in [`guest/runtime/build_mesa.sh`](guest/runtime/build_mesa.sh)): <https://gitlab.freedesktop.org/mesa/mesa>
  - `venus-protocol` (`v1.1.3`): <https://gitlab.freedesktop.org/virgl/venus-protocol>
  - KosmicKrisp (Vulkan-on-Metal ICD from LunarG Vulkan SDK 1.4 / upstream Mesa): <https://github.com/LunarG/KosmicKrisp>
- **License**: MIT License (some individual Mesa source files carry compatible BSD, Boost, or CC0 notices; [`Mesa-MIT.txt`](macos/Sources/MacmonyApp/Resources/Licenses/Mesa-MIT.txt))
- **Usage**:
  - **Host (`Contents/Frameworks/libvulkan_kosmickrisp.dylib`)**: Primary macOS Metal Vulkan 1.4 ICD bundled directly inside `Macmony.app` (with `Contents/Resources/vulkan/icd.d/libkosmickrisp_icd.json`) to accelerate guest Vulkan 1.4 commands over `virglrenderer` Venus.
  - **Guest (`payload.tar.zst`)**: Patched with [`drivers/mesa/mesa.patch`](drivers/mesa/mesa.patch) (MIT) and compiled into the guest Venus Vulkan ICD (`libvulkan_virtio.so`), Zink + HarmonyOS EGL/GLES stack (`libEGL_impl.so`, `libGLESv1/2/3_impl.so`, `libgallium-*.so`), and optional software lavapipe (`libvulkan_lvp.so`).

---

## virglrenderer

- **Source**: <https://gitlab.freedesktop.org/virgl/virglrenderer> (pinned commit `605ec0aa315efe8d703a391f81de7b627c7bf986` in [`macos/Vendor/build_virglrenderer.sh`](macos/Vendor/build_virglrenderer.sh))
- **License**: MIT License ([`virglrenderer-MIT.txt`](macos/Sources/MacmonyApp/Resources/Licenses/virglrenderer-MIT.txt))
- **Usage**: Host in-process Virtio-GPU Venus 3D renderer (`Contents/Frameworks/libvirglrenderer.1.dylib`), built natively for Apple Silicon ARM64 with Macmony's macOS `MTLHeap` zero-copy export/import, dma-buf shared memory, persistent `VkPipelineCache`, and QoS thread patches (`macos/Vendor/patches/`).

---

## Khronos Vulkan-Loader, Vulkan-Headers & MoltenVK

- **Sources**:
  - `Vulkan-Loader` (1.4): <https://github.com/KhronosGroup/Vulkan-Loader>
  - `Vulkan-Headers` (1.4): <https://github.com/KhronosGroup/Vulkan-Headers>
  - `MoltenVK` (1.4): <https://github.com/KhronosGroup/MoltenVK>
- **License**: Apache License 2.0 ([`Apache-2.0.txt`](macos/Sources/MacmonyApp/Resources/Licenses/Apache-2.0.txt))
- **Usage**:
  - `Contents/Frameworks/libvulkan.1.dylib` (arm64-thinned Vulkan ICD loader) and `Contents/Frameworks/libMoltenVK.dylib` (arm64-thinned Vulkan-on-Metal portability ICD, with `Contents/Resources/vulkan/icd.d/MoltenVK_icd.json`) are bundled inside `Macmony.app` so users do not need to install the Vulkan SDK separately. MoltenVK serves as a runtime-selectable fallback graphics backend.
  - Vulkan API headers (provided by the ARM64 musl guest build environment in `guest/runtime/`) are used when compiling guest Vulkan drivers.

---

## OpenHarmony Components & Interface Headers

- **Sources**: Public OpenHarmony repositories (<https://github.com/openharmony>, pinned commits in [`chip/sources.txt`](chip/sources.txt))
- **Licenses**:
  - **Apache License 2.0** ([`Apache-2.0.txt`](macos/Sources/MacmonyApp/Resources/Licenses/Apache-2.0.txt)), Copyright (c) Huawei Device Co., Ltd.:
    - Audio VDI interface headers (`drivers/audio/audio_vdi/`)
    - Pointer motion acceleration configuration (`overlay/multimodalinput/`, from `multimodalinput_input` commit `765943786`, with `MouseDynamic` adjusted)
    - HUKS, PIN, and UserAuth software security chip drivers (`security_huks`, `drivers_peripheral`, `drivers_interface`, `commonlibrary_c_utils`, `hiviewdfx_hilog`, `useriam_user_auth_framework`), fetched and built by [`guest/runtime/build_chip.sh`](guest/runtime/build_chip.sh) and patched by [`chip/msh.patch`](chip/msh.patch) (Apache-2.0)
  - **BSD 3-Clause License & Mulan Permissive Software License v2 (Mulan PSL v2)** ([`BSD-3-Clause-and-MulanPSL-2.0.txt`](macos/Sources/MacmonyApp/Resources/Licenses/BSD-3-Clause-and-MulanPSL-2.0.txt)):
    - OpenHarmony HDF `hdi-gen` (`drivers_hdf_core`) and `third_party_bounds_checking_function`, fetched and run by [`guest/runtime/build_chip.sh`](guest/runtime/build_chip.sh) during software security chip builds.

---

## LLVM `libc++` (`15.0.7`)

- **Source**: <https://github.com/llvm/llvm-project> (`llvmorg-15.0.7`)
- **License**: Apache License 2.0 with LLVM Exception ([`Apache-2.0-LLVM-Exception.txt`](macos/Sources/MacmonyApp/Resources/Licenses/Apache-2.0-LLVM-Exception.txt))
- **Usage**: C++ standard library headers fetched by [`guest/runtime/build_chip.sh`](guest/runtime/build_chip.sh) when building the HarmonyOS-compatible software security chip libraries.

---

## musl libc, zlib, Zstandard (`zstd`), and OpenSSL

- **musl libc**: <https://musl.libc.org/> — **MIT License** ([`musl-MIT.txt`](macos/Sources/MacmonyApp/Resources/Licenses/musl-MIT.txt)). C standard library headers and ARM64 musl target (`guest/runtime/`) used to compile guest ARM64 binaries compatible with HarmonyOS userland.
- **zlib**: <https://zlib.net/> — **zlib License** ([`Zlib.txt`](macos/Sources/MacmonyApp/Resources/Licenses/Zlib.txt)). Compression library (`guest/runtime/`) and static DEFLATE decompression in guest maintenance tooling.
- **Zstandard (`zstd`)**: <https://github.com/facebook/zstd> — **BSD 3-Clause License** ([`Zstd-BSD-3-Clause.txt`](macos/Sources/MacmonyApp/Resources/Licenses/Zstd-BSD-3-Clause.txt)). Compression library and archive format used for `payload.tar.zst` and Mesa build headers.
- **OpenSSL (3.x)**: <https://www.openssl.org/> — **Apache License 2.0** ([`Apache-2.0.txt`](macos/Sources/MacmonyApp/Resources/Licenses/Apache-2.0.txt)). Used inside the Maintenance MicroVM (`maintenance-initramfs.cpio.gz`) for SHA-256 verification and local software TEE key/certificate generation (`/dev/msh_tee`).

---

## Proprietary Software Non-Redistribution Boundaries

1. **No HUAWEI Firmware Included**: Neither this repository nor distributed `Macmony.app` / `Macmony.dmg` artifacts contain any proprietary HUAWEI firmware images, HarmonyOS system binaries, fonts, or `.hap` packages. Users obtain official MateBook Pro HarmonyOS PC firmware directly from official Huawei HOTA servers or supply their own local `update_full_base.zip` archive during local setup.
2. **Original App Artwork**: Macmony's application icon (`macos/Sources/MacmonyApp/Resources/AppIcon.icns`) is generated procedurally from scratch by [`macos/scripts/generate_app_icon.swift`](macos/scripts/generate_app_icon.swift) using CoreGraphics/AppKit and contains no Huawei, Apple, or Google copyrighted artwork or trademarks.
