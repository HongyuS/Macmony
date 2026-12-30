# Host Vendor Dependencies (`virglrenderer` Venus)

Macmony accelerates guest Vulkan commands on Apple Silicon macOS using upstream
`virglrenderer` (Venus protocol v1.1.3) running in-process with threaded render
workers, backed by the host Vulkan SDK (KosmicKrisp by default, or MoltenVK).

## Prerequisites

- macOS 27+ on Apple Silicon (ARM64)
- Vulkan SDK installed (providing `/usr/local/lib/libvulkan.1.dylib` and ICD
  manifests `libkosmickrisp_icd.json` / `MoltenVK_icd.json`)
- Build tools: `meson`, `ninja`, `pkg-config`, `python3` (Homebrew)

## Building `libvirglrenderer`

```bash
./macos/Vendor/build_virglrenderer.sh
```

By default this installs `libvirglrenderer.1.dylib` into
`macos/.build/vendor/virglrenderer/lib/`, which `MacmonyVirgl` discovers
automatically at runtime. You can override the install prefix with
`--prefix <dir>` (or `MACMONY_VIRGL_PREFIX`) and point the host runtime at a
specific dylib via `MACMONY_VIRGL_LIB=/path/to/libvirglrenderer.1.dylib`.

## Selecting the Host Vulkan Backend

Set `MACMONY_VULKAN_BACKEND` before launching `macmony-cli`:

- `MACMONY_VULKAN_BACKEND=kosmickrisp` (default): uses KosmicKrisp (Vulkan 1.4
  on Metal, full attachment feedback-loop support).
- `MACMONY_VULKAN_BACKEND=moltenvk`: uses MoltenVK for A/B comparison and
  debugging.

## Vulkan Validation Layer

Set `MACMONY_VK_VALIDATION=1` before launching `macmony-cli` to enable
`VK_LAYER_KHRONOS_validation` inside `virglrenderer` Venus and record any host
validation errors.

## Local Patches (`patches/`)

- `0001-venus-macos-external-memory-dma-buf.patch`: exposes
  `VK_EXT_external_memory_dma_buf` over POSIX shared memory imported via
  `VK_EXT_external_memory_host` on macOS, enabling zero-copy guest `dma_buf`
  export for scanout buffers while keeping device-local optimal images on
  native Metal heaps.
- `0002-venus-macos-mtlheap-export.patch`: exports Vulkan device-local
  `MTLHeap` handles via `VK_EXT_external_memory_metal` for zero-copy Metal
  scanout texture aliasing and direct VideoToolbox NV12/P010 GPU blitting.
- `0003-venus-macos-mtlheap-import.patch`: enables cross-device `MTLHeap`
  import on macOS so sibling guest Vulkan contexts share exported scanout and
  video planes without CPU copies.
- `0004-venus-macos-pipeline-cache-qos.patch`: adds a persistent disk-backed
  shared host `VkPipelineCache` with async low-priority flushing, caps
  `vkr_ring_relax` sleep at 200 µs, and elevates `vkr-ring`/`vkr-queue` threads
  to `QOS_CLASS_USER_INTERACTIVE`.
- `0005-venus-macos-server-sync-qos.patch`: elevates the in-process render
  server, per-context worker (`render_context_run`), and async fence watcher
  (`proxy_context_sync_thread`) threads to `QOS_CLASS_USER_INTERACTIVE` on
  macOS to prevent Apple Silicon E-core priority inversion against the host
  Virtio-GPU device queue.
