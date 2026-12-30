# Guest Runtime, Drivers, Security Chip & Mesa Build Pipeline (`aarch64-linux-musl`)

Reproducible OrbStack / Docker `linux/arm64` (`alpine:3.25`) build pipeline for HarmonyOS PC guest components. All build caches, fetched sources, and artifacts are written to an external output directory (`--out-dir`), keeping the git repository completely clean.

## Components Built

1. **Sysroot (`build_sysroot.sh`)**:
   - Populates `<out>/sysroot/` with `aarch64-linux-musl` headers, kernel headers, clang resource headers, Vulkan headers, and `libc.so` (`DT_SONAME=libc.so`).
   - When `--ohos-rootfs <dir>` is supplied, copies HarmonyOS's `system/lib/ld-musl-aarch64.so.1` directly as `libc.so`; otherwise patches Alpine's musl `SONAME` to `libc.so` so every built shared library links cleanly against HarmonyOS's dynamic linker without requiring a firmware image at build time.
2. **Runtime (`build_runtime.sh`)**:
   - Compiles freestanding static `msh` + `msh.entry` (`rt_entry` symbol address) with `-mno-outline-atomics` into `<out>/runtime/`.
3. **VDI Drivers & Helpers (`build_drivers.sh`)**:
   - Compiles all 14 guest VDI libraries and helper binaries into `<out>/drivers/`, including:
     - `vulkan.msh.so` (configurable backend ICD via `MACMONY_VK_ICD`, backend-gated `VK_EXT_rasterization_order_attachment_access`, spec-compliant SPIR-V `ArrayStride 0` sanitizer, 0-width blit clamp, and HPS frosted-glass blur shaders).
     - `libdisplay_composer_vdi_impl.z.so` & `libdisplay_buffer_vdi_impl.z.so` (AF_VSOCK `MDSP` v1 display transport on `VMADDR_CID_HOST=2`, default port `5000` / `MACMONY_DISP_VSOCK_PORT`, plus `memfd_create` fallback).
   - Builds and runs the `aarch64-linux-musl` C++ unit tests (`test_spirv_sanitize`, `test_vsock_disp`).
4. **Software Security Chip (`build_chip.sh`)**:
   - Fetches pinned OpenHarmony public sources + `libcxx-15.0.7`, compiles `hdi-gen` with `-fsigned-char` (required on ARM64 where default `char` is unsigned), and builds `libhuks_ca_hdi.z.so`, `libuser_auth_interface_service_4.1.z.so`, and `libpin_auth_interface_service_3.0.z.so` into `<out>/chip/out/` using stub libraries generated from `chip/names.txt`.
5. **Mesa (`build_mesa.sh`)**:
   - Fetches Mesa at pinned commit `3942883ac0861246d0e275082177530b51612afc` (and `venus-protocol` `v1.1.3`), applies `drivers/mesa/mesa.patch`, and builds:
     - **Zink + HarmonyOS EGL/GLES** (`platform_ohos.c` + HiShell GLSL patch): `<out>/mesa/out/gles/{libEGL_impl.so,libGLESv1_impl.so,libGLESv2_impl.so,libGLESv3_impl.so,libgallium-27.0.0-devel.so}` (depends only on `libc.so`).
     - **Mesa lavapipe** (`libvulkan_lvp.so`, software Vulkan 1.4 ICD with static LLVM and static `libstdc++`/`libgcc`, `$ORIGIN` RPATH, and bundled runtime deps patched to `libc.so`): `<out>/mesa/out/libvulkan_lvp.so`.
     - **Mesa Venus** (`libvulkan_virtio.so`, virtio-gpu Vulkan 1.4 ICD with `$ORIGIN` RPATH and bundled `libdrm.so.2` patched to `libc.so`, verified 0 unresolved symbols against HarmonyOS `libc.so`): `<out>/mesa/out/libvulkan_virtio.so`.

## Usage

```bash
# Full build (output directory must be outside the git repository)
guest/runtime/build_all.sh \
  --out-dir /path/to/stage1-build \
  --ohos-rootfs /path/to/matebook-dev \
  --log-dir /path/to/logs

# Build specific stages only
guest/runtime/build_all.sh \
  --out-dir /path/to/stage1-build \
  --only sysroot,runtime,drivers
```

## Standalone Unit Tests

Host (macOS ARM64) or guest (`aarch64-linux-musl`):

```bash
# SPIR-V ArrayStride 0 sanitizer unit tests
clang++ -std=c++20 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined \
  -Idrivers/vulkan guest/runtime/tests/test_spirv_sanitize.cc -o /tmp/test_spirv_sanitize
/tmp/test_spirv_sanitize

# AF_VSOCK MDSP v1 wire protocol unit tests
clang++ -std=c++20 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined \
  -Idrivers/display guest/runtime/tests/test_vsock_disp.cc -o /tmp/test_vsock_disp
/tmp/test_vsock_disp
```

End-to-end `vulkan.msh.so` -> `libvulkan_lvp.so` ICD smoke test (`guest/runtime/tests/test_icd_lavapipe.cc`) runs inside the `aarch64-linux-musl` builder container.
