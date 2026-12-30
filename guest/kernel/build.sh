#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEFAULT_KERNEL_VERSION="6.12.123"
DEFAULT_KERNEL_SHA256="392e4f76ff9c70efabf4dc6d35ed340934b8b8c58e1c02fe8e19c53d842d37d5"
DOCKER_IMAGE="${MACMONY_KERNEL_DOCKER_IMAGE:-macmony-kernel-builder:arm64}"
MAINT_DOCKER_IMAGE="${MACMONY_MAINT_DOCKER_IMAGE:-macmony-maint-builder:arm64}"

KERNEL_VERSION="${MACMONY_KERNEL_VERSION:-$DEFAULT_KERNEL_VERSION}"
OUT_DIR="${MACMONY_KERNELS_DIR:-$SCRIPT_DIR/out}"
CACHE_DIR="${MACMONY_KERNEL_CACHE_DIR:-}"
JOBS=""
IN_CONTAINER=0
IN_MAINT_CONTAINER=0
SKIP_KERNEL=0
SKIP_INITRAMFS=0
BUILD_MAINTENANCE=0

usage() {
    cat <<'EOF'
Usage: build.sh [options]

Builds a 4 KB-page ARM64 Linux kernel (Image), minimal busybox boot initramfs
(initramfs.cpio.gz), and optionally the zero-Docker maintenance microVM
initramfs (maintenance-initramfs.cpio.gz) inside native linux/arm64 Docker
containers.

Options:
  --out-dir <dir>         Output directory for Image, initramfs.cpio.gz,
                          maintenance-initramfs.cpio.gz, kernel.config
                          (default: $MACMONY_KERNELS_DIR or ./out)
  --cache-dir <dir>       Cache directory for kernel tarball and build tree
                          (default: <out-dir>/.build-cache)
  --kernel-version <ver>  Linux kernel version to fetch and build (default: 6.12.123)
  --jobs <n>              Parallel make jobs (default: nproc)
  --initramfs-only        Rebuild only initramfs.cpio.gz
  --kernel-only           Rebuild only Image and kernel.config
  --maintenance           Also build maintenance-initramfs.cpio.gz
  --maintenance-only      Rebuild only maintenance-initramfs.cpio.gz
  --in-container          Internal flag used inside the kernel Docker container
  --in-maint-container    Internal flag used inside the maintenance Docker container
  -h, --help              Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out-dir)
            OUT_DIR="$2"
            shift 2
            ;;
        --cache-dir)
            CACHE_DIR="$2"
            shift 2
            ;;
        --kernel-version)
            KERNEL_VERSION="$2"
            shift 2
            ;;
        --jobs)
            JOBS="$2"
            shift 2
            ;;
        --initramfs-only)
            SKIP_KERNEL=1
            shift
            ;;
        --kernel-only)
            SKIP_INITRAMFS=1
            shift
            ;;
        --maintenance)
            BUILD_MAINTENANCE=1
            shift
            ;;
        --maintenance-only)
            SKIP_KERNEL=1
            SKIP_INITRAMFS=1
            BUILD_MAINTENANCE=1
            shift
            ;;
        --in-container)
            IN_CONTAINER=1
            shift
            ;;
        --in-maint-container)
            IN_MAINT_CONTAINER=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ -z "$CACHE_DIR" ]]; then
    CACHE_DIR="$OUT_DIR/.build-cache"
fi
mkdir -p "$CACHE_DIR"
CACHE_DIR="$(cd "$CACHE_DIR" && pwd)"

# Mandatory kernel config invariants verified before and after compilation.
MANDATORY_CONFIGS=(
    CONFIG_ARM64_4K_PAGES
    CONFIG_PREEMPT
    CONFIG_HZ_1000
    CONFIG_NO_HZ_IDLE
    CONFIG_HIGH_RES_TIMERS
    CONFIG_TRANSPARENT_HUGEPAGE_MADVISE
    CONFIG_BPF_JIT_ALWAYS_ON
    CONFIG_VIRTIO_PCI
    CONFIG_VIRTIO_MMIO
    CONFIG_VIRTIO_CONSOLE
    CONFIG_HVC_DRIVER
    CONFIG_VIRTIO_BLK
    CONFIG_VIRTIO_NET
    CONFIG_VIRTIO_FS
    CONFIG_FUSE_FS
    CONFIG_VSOCKETS
    CONFIG_VIRTIO_VSOCKETS
    CONFIG_VIRTIO_INPUT
    CONFIG_SOUND
    CONFIG_SND
    CONFIG_SND_TIMER
    CONFIG_SND_HRTIMER
    CONFIG_SND_PCM
    CONFIG_SND_VIRTIO
    CONFIG_SND_USB_AUDIO
    CONFIG_SCSI
    CONFIG_BLK_DEV_SD
    CONFIG_USB_STORAGE
    CONFIG_USB_UAS
    CONFIG_USB_ACM
    CONFIG_USB_SERIAL
    CONFIG_USB_SERIAL_FTDI_SIO
    CONFIG_USB_SERIAL_CP210X
    CONFIG_USB_SERIAL_CH341
    CONFIG_HIDRAW
    CONFIG_USB_VIDEO_CLASS
    CONFIG_MSDOS_PARTITION
    CONFIG_EFI_PARTITION
    CONFIG_VFAT_FS
    CONFIG_EXFAT_FS
    CONFIG_NTFS3_FS
    CONFIG_HFSPLUS_FS
    CONFIG_NLS_CODEPAGE_437
    CONFIG_NLS_CODEPAGE_936
    CONFIG_NLS_ISO8859_1
    CONFIG_NLS_UTF8
    CONFIG_DRM
    CONFIG_DRM_VIRTIO_GPU
    CONFIG_DRM_VIRTIO_GPU_KMS
    CONFIG_DRM_GEM_SHMEM_HELPER
    CONFIG_DMA_SHARED_BUFFER
    CONFIG_VIRTIO_DMA_SHARED_BUFFER
    CONFIG_UDMABUF
    CONFIG_DMABUF_HEAPS
    CONFIG_DMABUF_HEAPS_SYSTEM
    CONFIG_SYNC_FILE
    CONFIG_MEMFD_CREATE
    CONFIG_TMPFS
    CONFIG_TMPFS_XATTR
    CONFIG_TMPFS_POSIX_ACL
    CONFIG_EXT4_FS
    CONFIG_EXT4_FS_SECURITY
    CONFIG_EXT4_FS_POSIX_ACL
    CONFIG_EROFS_FS
    CONFIG_SECCOMP
    CONFIG_SECCOMP_FILTER
    CONFIG_NAMESPACES
    CONFIG_CGROUPS
    CONFIG_CFS_BANDWIDTH
    CONFIG_INET
    CONFIG_UNIX
    CONFIG_PACKET
    CONFIG_NETFILTER
    CONFIG_SERIAL_AMBA_PL011
    CONFIG_SERIAL_AMBA_PL011_CONSOLE
    CONFIG_SERIAL_EARLYCON
)

verify_config() {
    local cfg="$1"
    local missing=0
    for sym in "${MANDATORY_CONFIGS[@]}"; do
        if ! grep -qx "${sym}=y" "$cfg"; then
            echo "ERROR: Mandatory kernel option missing or not built-in (=y): ${sym}" >&2
            grep -E "^(# )?${sym}[= ]" "$cfg" >&2 || true
            missing=1
        fi
    done
    if grep -qx "CONFIG_ARM64_16K_PAGES=y" "$cfg" || grep -qx "CONFIG_ARM64_64K_PAGES=y" "$cfg"; then
        echo "ERROR: Non-4K page size enabled in ${cfg}" >&2
        missing=1
    fi
    if [[ "$missing" -ne 0 ]]; then
        return 1
    fi
    echo "Verified ${#MANDATORY_CONFIGS[@]} mandatory kernel config options (=y) including CONFIG_ARM64_4K_PAGES=y."
}

copy_elf_shared_deps() {
    local bin="$1"
    local rootfs="$2"
    local lib
    while IFS= read -r lib; do
        [[ -n "$lib" && -e "$lib" ]] || continue
        local dir
        dir="$(dirname "$lib")"
        mkdir -p "${rootfs}${dir}"
        if [[ -L "$lib" ]]; then
            cp -a "$lib" "${rootfs}${lib}"
            local real
            real="$(readlink -f "$lib")"
            if [[ -n "$real" && -e "$real" ]]; then
                mkdir -p "${rootfs}$(dirname "$real")"
                cp -a "$real" "${rootfs}${real}"
            fi
        else
            cp -a "$lib" "${rootfs}${lib}"
        fi
    done < <(ldd "$bin" 2>/dev/null | awk '{
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^\//) {
                print $i
            }
        }
    }' | sort -u)
}

run_in_maint_container() {
    local arch
    arch="$(uname -m)"
    if [[ "$arch" != "aarch64" ]]; then
        echo "ERROR: Expected native aarch64 container, got ${arch}" >&2
        exit 1
    fi

    echo "Building compact maintenance-initramfs.cpio.gz (aarch64-linux-musl)..."
    local rootfs
    rootfs="$(mktemp -d /tmp/macmony-maint-initramfs.XXXXXX)"
    trap "rm -rf '${rootfs}'" EXIT

    mkdir -p "$rootfs"/{bin,sbin,lib,usr/bin,usr/sbin,usr/lib,proc,sys,dev,dev/pts,dev/shm,tmp,run,etc,mnt,mnt/rootfs,mnt/firmware,mnt/payload,mnt/config}

    # 1. Static BusyBox + applet symlinks
    local busybox_bin=""
    if [[ -x /bin/busybox.static ]]; then
        busybox_bin="/bin/busybox.static"
    else
        busybox_bin="$(command -v busybox)"
    fi
    cp "$busybox_bin" "$rootfs/bin/busybox"
    chmod 0755 "$rootfs/bin/busybox"

    local applet
    for applet in $("${rootfs}/bin/busybox" --list); do
        if [[ ! -e "$rootfs/bin/$applet" ]]; then
            ln -s busybox "$rootfs/bin/$applet"
        fi
    done

    # 2. e2fsprogs (mke2fs/mkfs.ext4, e2fsck/fsck.ext4, resize2fs) + minimal musl runtime libs
    local mke2fs_bin e2fsck_bin resize2fs_bin
    mke2fs_bin="$(command -v mke2fs)"
    e2fsck_bin="$(command -v e2fsck)"
    resize2fs_bin="$(command -v resize2fs)"

    cp "$mke2fs_bin" "$rootfs/sbin/mke2fs"
    cp "$e2fsck_bin" "$rootfs/sbin/e2fsck"
    cp "$resize2fs_bin" "$rootfs/sbin/resize2fs"
    chmod 0755 "$rootfs/sbin/mke2fs" "$rootfs/sbin/e2fsck" "$rootfs/sbin/resize2fs"
    ln -s mke2fs "$rootfs/sbin/mkfs.ext4"
    ln -s e2fsck "$rootfs/sbin/fsck.ext4"

    copy_elf_shared_deps "$mke2fs_bin" "$rootfs"
    copy_elf_shared_deps "$e2fsck_bin" "$rootfs"
    copy_elf_shared_deps "$resize2fs_bin" "$rootfs"

    if [[ -f /etc/mke2fs.conf ]]; then
        cp /etc/mke2fs.conf "$rootfs/etc/mke2fs.conf"
    fi
    cat > "$rootfs/etc/e2fsck.conf" <<'EOF'
[options]
broken_system_clock = true
EOF

    # 3. Compile guest/firmware/image.cc statically for aarch64-linux-musl
    echo "Compiling static /bin/image from guest/firmware/image.cc..."
    g++ -std=c++20 -O2 -DMAIN -static \
        -o "$rootfs/bin/image" \
        "$REPO_ROOT/guest/firmware/image.cc"
    strip "$rootfs/bin/image"
    chmod 0755 "$rootfs/bin/image"

    # 4. Compile guest/kernel/maintenance/macmony_maint.cc statically for aarch64-linux-musl
    echo "Compiling static /bin/macmony_maint (zlib + zstd + libcrypto)..."
    g++ -std=c++20 -O2 -Wall -Wextra -Werror \
        -ffunction-sections -fdata-sections -Wl,--gc-sections \
        -static \
        "$SCRIPT_DIR/maintenance/maint_core.cc" \
        "$SCRIPT_DIR/maintenance/macmony_maint.cc" \
        -lz -lzstd -lcrypto -pthread \
        -o "$rootfs/bin/macmony_maint"
    strip "$rootfs/bin/macmony_maint"
    chmod 0755 "$rootfs/bin/macmony_maint"

    # Verify static linkage (no PT_INTERP and no DT_NEEDED) and self-contained execution.
    file "$rootfs/bin/image" "$rootfs/bin/macmony_maint"
    for static_bin in "$rootfs/bin/image" "$rootfs/bin/macmony_maint"; do
        if readelf -l "$static_bin" 2>/dev/null | grep -q "INTERP" || \
           readelf -d "$static_bin" 2>/dev/null | grep -q "(NEEDED)"; then
            echo "ERROR: ${static_bin} must be statically linked" >&2
            readelf -d "$static_bin" >&2 || true
            exit 1
        fi
    done

    # 5. Install maintenance /init script and verify syntax
    cp "$SCRIPT_DIR/maintenance/init" "$rootfs/init"
    chmod 0755 "$rootfs/init"
    "$rootfs/bin/busybox" sh -n "$rootfs/init"

    # Verify e2fsprogs and macmony_maint execute cleanly inside the initramfs tree
    chroot "$rootfs" /sbin/mke2fs -V 2>&1 | head -n 1
    chroot "$rootfs" /sbin/resize2fs -V 2>&1 | head -n 1 || true
    chroot "$rootfs" /bin/macmony_maint --help 2>&1 | head -n 1
    # e2fsck opens /dev/null early; verify dynamic link resolution directly via musl loader.
    chroot "$rootfs" /lib/ld-musl-aarch64.so.1 --list /sbin/e2fsck >/dev/null

    # Pack deterministically
    (
        cd "$rootfs"
        find . -print0 | LC_ALL=C sort -z | cpio --null --quiet -o -H newc | gzip -9 > "$OUT_DIR/maintenance-initramfs.cpio.gz"
    )

    echo "Maintenance initramfs build complete:"
    ls -lh "$OUT_DIR/maintenance-initramfs.cpio.gz"
    file "$OUT_DIR/maintenance-initramfs.cpio.gz"
    (cd "$OUT_DIR" && sha256sum maintenance-initramfs.cpio.gz)
}

run_in_container() {
    local arch
    arch="$(uname -m)"
    if [[ "$arch" != "aarch64" ]]; then
        echo "ERROR: Expected native aarch64 container, got ${arch}" >&2
        exit 1
    fi

    if [[ -z "$JOBS" ]]; then
        JOBS="$(nproc)"
    fi

    if [[ "$SKIP_KERNEL" -eq 0 ]]; then
        local major="${KERNEL_VERSION%%.*}"
        local tarball_name="linux-${KERNEL_VERSION}.tar.xz"
        local tarball_path="${CACHE_DIR}/${tarball_name}"
        local url="https://cdn.kernel.org/pub/linux/kernel/v${major}.x/${tarball_name}"
        local src_dir="${CACHE_DIR}/linux-${KERNEL_VERSION}"
        local build_dir="${CACHE_DIR}/build-${KERNEL_VERSION}"

        if [[ ! -f "$tarball_path" ]]; then
            echo "Downloading ${url}..."
            curl -fL --retry 3 --retry-delay 2 -o "${tarball_path}.part" "$url"
            mv "${tarball_path}.part" "$tarball_path"
        fi

        if [[ "$KERNEL_VERSION" == "$DEFAULT_KERNEL_VERSION" ]]; then
            echo "${DEFAULT_KERNEL_SHA256}  ${tarball_path}" | sha256sum -c -
        else
            echo "Fetching upstream sha256sums.asc for verification..."
            local sums_file="${CACHE_DIR}/sha256sums-v${major}.x.asc"
            curl -fLsS -o "$sums_file" "https://cdn.kernel.org/pub/linux/kernel/v${major}.x/sha256sums.asc"
            local expected
            expected="$(awk -v f="$tarball_name" '$2 == f { print $1; exit }' "$sums_file")"
            if [[ -z "$expected" ]]; then
                echo "ERROR: Could not find SHA-256 entry for ${tarball_name}" >&2
                exit 1
            fi
            echo "${expected}  ${tarball_path}" | sha256sum -c -
        fi

        if [[ ! -d "$src_dir" ]]; then
            echo "Extracting ${tarball_name}..."
            tar -xf "$tarball_path" -C "$CACHE_DIR"
        fi

        if [[ -d "$SCRIPT_DIR/patches" ]]; then
            local p
            for p in "$SCRIPT_DIR/patches"/*.patch; do
                [[ -f "$p" ]] || continue
                if patch -d "$src_dir" -p1 --forward --dry-run -s < "$p" >/dev/null 2>&1; then
                    echo "Applying kernel patch: $(basename "$p")"
                    patch -d "$src_dir" -p1 --forward < "$p"
                elif patch -d "$src_dir" -p1 --reverse --dry-run -s < "$p" >/dev/null 2>&1; then
                    echo "Kernel patch already applied: $(basename "$p")"
                else
                    echo "ERROR: Kernel patch failed to apply cleanly: $p" >&2
                    exit 1
                fi
            done
        fi

        mkdir -p "$build_dir"
        echo "Configuring Linux ${KERNEL_VERSION} (ARCH=arm64, 4 KB pages)..."
        make -C "$src_dir" O="$build_dir" ARCH=arm64 defconfig
        ARCH=arm64 "$src_dir/scripts/kconfig/merge_config.sh" -m -O "$build_dir" \
            "$build_dir/.config" "$SCRIPT_DIR/macmony_arm64_4k.config"
        make -C "$src_dir" O="$build_dir" ARCH=arm64 olddefconfig

        verify_config "$build_dir/.config"

        echo "Building Linux ${KERNEL_VERSION} Image with -j${JOBS}..."
        make -C "$src_dir" O="$build_dir" ARCH=arm64 -j"$JOBS" Image

        verify_config "$build_dir/.config"
        cp -f "$build_dir/arch/arm64/boot/Image" "$OUT_DIR/Image"
        cp -f "$build_dir/.config" "$OUT_DIR/kernel.config"

        echo "Kernel build complete:"
        ls -lh "$OUT_DIR/Image" "$OUT_DIR/kernel.config"
        file "$OUT_DIR/Image"
    fi

    if [[ "$SKIP_INITRAMFS" -eq 0 ]]; then
        echo "Building minimal busybox initramfs..."
        local rootfs
        rootfs="$(mktemp -d /tmp/macmony-initramfs.XXXXXX)"
        trap "rm -rf '${rootfs}'" EXIT

        mkdir -p "$rootfs"/{bin,sbin,usr/bin,usr/sbin,proc,sys,dev,dev/pts,dev/shm,tmp,run,etc,mnt,mnt/rootfs,mnt/host,mnt/sideload,mnt/shared,root}

        local busybox_bin
        busybox_bin="$(command -v busybox)"
        cp "$busybox_bin" "$rootfs/bin/busybox"
        chmod 0755 "$rootfs/bin/busybox"

        # Install busybox applet symlinks into the initramfs root.
        local applet
        for applet in $("${rootfs}/bin/busybox" --list); do
            if [[ ! -e "$rootfs/bin/$applet" ]]; then
                ln -s busybox "$rootfs/bin/$applet"
            fi
        done

        # Build static page size query helper using sysconf(_SC_PAGESIZE).
        gcc -static -Os -Wall -Wextra -Werror \
            -o "$rootfs/bin/pagesize" "$SCRIPT_DIR/initramfs/pagesize.c"
        strip "$rootfs/bin/pagesize"
        chmod 0755 "$rootfs/bin/pagesize"

        # Verify pagesize helper inside the container.
        local detected_ps
        detected_ps="$("$rootfs/bin/pagesize")"
        echo "Container check: /bin/pagesize -> ${detected_ps}"
        if [[ "$detected_ps" != "4096" ]]; then
            echo "ERROR: Expected pagesize helper to print 4096 in container, got '${detected_ps}'" >&2
            exit 1
        fi

        cp "$SCRIPT_DIR/initramfs/init" "$rootfs/init"
        chmod 0755 "$rootfs/init"
        "$rootfs/bin/busybox" sh -n "$rootfs/init"

        cp "$SCRIPT_DIR/initramfs/udhcpc.script" "$rootfs/etc/udhcpc.script"
        chmod 0755 "$rootfs/etc/udhcpc.script"
        "$rootfs/bin/busybox" sh -n "$rootfs/etc/udhcpc.script"

        (
            cd "$rootfs"
            find . -print0 | LC_ALL=C sort -z | cpio --null --quiet -o -H newc | gzip -9 > "$OUT_DIR/initramfs.cpio.gz"
        )

        echo "Initramfs build complete:"
        ls -lh "$OUT_DIR/initramfs.cpio.gz"
        file "$OUT_DIR/initramfs.cpio.gz"
    fi

    echo "Output SHA-256 digests:"
    (cd "$OUT_DIR" && sha256sum Image initramfs.cpio.gz kernel.config 2>/dev/null || true)
}

if [[ "$IN_MAINT_CONTAINER" -eq 1 ]]; then
    run_in_maint_container
    exit 0
fi

if [[ "$IN_CONTAINER" -eq 1 ]]; then
    run_in_container
    exit 0
fi

# Host mode: build native linux/arm64 Docker builder image(s) and invoke this script inside them.
if ! command -v docker >/dev/null 2>&1; then
    echo "ERROR: docker is required to build the guest kernel and initramfs." >&2
    exit 1
fi

if [[ "$SKIP_KERNEL" -eq 0 || "$SKIP_INITRAMFS" -eq 0 ]]; then
    echo "Building Docker image ${DOCKER_IMAGE} (linux/arm64, target kernel-builder)..."
    docker build --platform linux/arm64 --target kernel-builder -t "$DOCKER_IMAGE" "$SCRIPT_DIR"

    DOCKER_ARGS=(
        --in-container
        --out-dir /out
        --cache-dir /cache
        --kernel-version "$KERNEL_VERSION"
    )
    if [[ -n "$JOBS" ]]; then
        DOCKER_ARGS+=(--jobs "$JOBS")
    fi
    if [[ "$SKIP_KERNEL" -eq 1 ]]; then
        DOCKER_ARGS+=(--initramfs-only)
    fi
    if [[ "$SKIP_INITRAMFS" -eq 1 ]]; then
        DOCKER_ARGS+=(--kernel-only)
    fi

    docker run --rm --platform linux/arm64 \
        -v "$SCRIPT_DIR:/src:ro" \
        -v "$OUT_DIR:/out" \
        -v "$CACHE_DIR:/cache" \
        "$DOCKER_IMAGE" \
        /src/build.sh "${DOCKER_ARGS[@]}"
fi

if [[ "$BUILD_MAINTENANCE" -eq 1 ]]; then
    echo "Building Docker image ${MAINT_DOCKER_IMAGE} (linux/arm64, target maint-builder)..."
    docker build --platform linux/arm64 --target maint-builder -t "$MAINT_DOCKER_IMAGE" "$SCRIPT_DIR"

    docker run --rm --platform linux/arm64 \
        -v "$REPO_ROOT:/repo:ro" \
        -v "$OUT_DIR:/out" \
        "$MAINT_DOCKER_IMAGE" \
        /repo/guest/kernel/build.sh --in-maint-container --out-dir /out
fi
