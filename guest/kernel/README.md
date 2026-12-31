# Macmony 4 KB ARM64 Guest Linux Kernel & Initramfs

This directory provides a reproducible native `linux/arm64` Docker build for the Macmony guest Linux kernel (`Image`) and minimal verification initramfs (`initramfs.cpio.gz`).

## Key Invariants

- **4 KB Guest Pages (`CONFIG_ARM64_4K_PAGES=y`)**: Required for HarmonyOS ARM64 ELF binaries and graphics buffer alignment, even when the Apple Silicon macOS host uses 16 KB pages.
- **Low-Latency Desktop Tuning**: Full preemption (`CONFIG_PREEMPT=y`), 1000 Hz tick with tickless idle (`CONFIG_HZ_1000=y`, `CONFIG_NO_HZ_IDLE=y`), high-resolution ALSA timer (`CONFIG_SND_HRTIMER=y`), 320 ms default `virtio_snd` PCM ring buffer headroom (`patches/0002-virtio-snd-default-buffer-320ms.patch`, overridable via `virtio_snd.pcm_buffer_ms=<ms>`), high-priority `virtio-gpu` and `virtio-vsock` completion workqueues (`patches/0003-virtio-highpri-wq.patch`), per-vCPU virtio IRQ affinity balancing, always-on BPF JIT (`CONFIG_BPF_JIT_ALWAYS_ON=y`), disabled syscall audit overhead, and opt-in transparent huge pages (`CONFIG_TRANSPARENT_HUGEPAGE_MADVISE=y`) to avoid unsolicited compaction stalls.
- **16 KiB Host-Visible Virtio-GPU Blob Alignment (`patches/0001-virtio-gpu-align-host-visible-blobs-16k.patch`)**: Aligns `virtio_gpu` host-visible shared memory (`VIRTIO_GPU_SHM_ID_HOST_VISIBLE = 1`) allocations and slot sizes to 16 KiB so 4 KB guest blobs map cleanly onto Apple Silicon 16 KB host pages without overlapping neighbors, while keeping userspace `mmap` and `dma-buf` sizes exact. Host coherent blobs should advertise `VIRTIO_GPU_MAP_CACHE_CACHED` (`0x01`) for ARM64 cacheable normal memory semantics.
- **Built-in Virtio & USB Passthrough Drivers**: `virtio-pci`, `virtio-mmio`, `virtio-console` (`hvc0`), `virtio-blk`, `virtio-net`, `virtio-fs`, `virtio-vsock`, `virtio-input`, `virtio-snd`, `virtio-gpu` (`DRM_VIRTIO_GPU` + `DRM_VIRTIO_GPU_KMS`), and xHCI USB host class drivers (`usb-storage`, `uas`, MBR/GPT partitions, `vfat`/`exfat`/`ntfs3`/`hfsplus` with UTF-8/CP437/CP936/ISO8859-1 NLS, `cdc_acm`, `usbserial` FTDI/CP210x/CH341, `hidraw`, `snd-usb-audio`, `uvcvideo`) are compiled built-in (`=y`) so the kernel boots directly from initramfs without module loading.
- **Graphics, Memory & Container Support**: `dma-buf` heaps (`DMABUF_HEAPS_SYSTEM`), `udmabuf` (`/dev/udmabuf` for Mesa `lavapipe` prime export & sync fences), `sync_file`, `memfd_create`, `tmpfs` (with xattr/ACL), `ext4` (with security/ACL/xattr), `erofs`, `overlayfs`, `seccomp` + filter, namespaces, cgroups, and full networking (`INET`, `UNIX`, `PACKET`, `NETFILTER`).
- **Console Support**: Both `console=hvc0` (Virtio console) and AMBA PL011 (`SERIAL_AMBA_PL011_CONSOLE`) with `earlycon`.

## Building

Run from macOS with an `aarch64` Linux Docker runtime (such as OrbStack):

```bash
./guest/kernel/build.sh --out-dir /path/to/output/kernels
```

Or specify `MACMONY_KERNELS_DIR`:

```bash
MACMONY_KERNELS_DIR=/path/to/output/kernels ./guest/kernel/build.sh
```

Outputs produced in `--out-dir`:
- `Image` — Uncompressed ARM64 Linux kernel image suitable for `VZLinuxBootLoader`
- `initramfs.cpio.gz` — Minimal static BusyBox initramfs with `/init` and static `/bin/pagesize`
- `kernel.config` — Final verified `.config` used to compile `Image`

## Initramfs Behavior

### Kernel Smoke Mode (default when `macmony.root=` and `macmony.boot=` are absent)

The minimal `/init` script mounts `/proc`, `/sys`, and `/dev`, then logs:
- `MACMONY_INIT_START`
- `PAGESIZE=4096` (queried dynamically via `sysconf(_SC_PAGESIZE)`)
- `VIRTIO_GPU_PCI_DETECTED` along with PCI vendor/device/class IDs and non-zero BAR ranges
- Listings of `/dev/dri*`, `/dev/vsock`, `/dev/hvc*`, `/dev/dma_heap/*`, and `/dev/udmabuf`
- `MACMONY_INIT_READY`
- Holds for `N` seconds based on `macmony.hold=N` in `/proc/cmdline` (default `5`), then logs `MACMONY_INIT_POWEROFF` and calls `poweroff -f`.

### Rootfs / Full Boot Mode (`macmony.root=/dev/vda`)

When `macmony.root=<block-dev>` (and/or `macmony.boot=<path>`) is specified on `/proc/cmdline`, `/init`:
- Mounts `/proc`, `/sys`, `/dev`, `/dev/pts`, `/dev/shm`, `/tmp`, `/run`, and `/sys/fs/cgroup` on the outer VM root (without `chroot`/`switch_root`).
- Sets `0666` permissions on `/dev/vsock`, `/dev/udmabuf`, `/dev/dma_heap/system`, `/dev/dri/*`, and `/dev/snd/*` if present, and logs `SND_VIRTIO_DIAG:` (`/dev/snd/*`, `/proc/asound/cards`, `/proc/asound/pcm`).
- Brings up `lo` and `eth0` (DHCP via `udhcpc` configuring IPv4, default route, `/etc/resolv.conf`, and propagating DNS + network metadata to `/mnt/rootfs`).
- Optionally mounts a Virtio-FS tag at `/mnt/host` when `macmony.virtiofs=<tag>` is passed, and automatically mounts the `sideload` Virtio-FS share at `/mnt/sideload` (overridable via `macmony.sideload_tag=<tag>`, disabled via `macmony.sideload=0`) and the `shared` Virtio-FS host folder at `/mnt/shared` (overridable via `macmony.shared_tag=<tag>`, forced read-only via `macmony.shared_ro=1`, disabled via `macmony.shared=0`, reporting `mode=ro|rw`) when attached.
- Waits up to `macmony.rootwait=N` seconds (default `10`) for `macmony.root`, mounts it read-write (`ext4`, `noatime,commit=60,user_xattr` with default journaling barriers preserved) at `/mnt/rootfs`, and prepares `/sys/fs/cgroup/bg-throttle` (`cpu.weight=10`) for throttling background daemons.
- Runs `/mnt/rootfs/macmony-boot.sh` (or custom `macmony.boot=<path>`) attached to `/dev/hvc0`, logs `MACMONY_BOOT_EXIT=<code>`, issues best-effort `/bin/fstrim -v /mnt/rootfs` on clean exit (`BOOT_RC=0`, controlled via `macmony.auto_trim=1|0`, default `1`) to punch unused APFS sparse holes, unmounts cleanly, logs `MACMONY_INIT_POWEROFF`, and calls `poweroff -f`.

## Recommended Kernel Command Lines

For kernel smoke verification (`VZVirtioConsoleDeviceConfiguration`):

```text
console=hvc0 rdinit=/init macmony.hold=5
```

For full ext4 rootfs boot (`--disk rootfs.ext4`):

```text
console=hvc0 rdinit=/init macmony.root=/dev/vda
```

If a PL011 serial device is attached, `console=ttyAMA0` and DeviceTree-discovered `earlycon` are also supported.
