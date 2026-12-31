#!/usr/bin/env bash
# Assemble a self-contained GuestRuntime/ bundle for Macmony.app containing:
#   - Image
#   - initramfs.cpio.gz
#   - maintenance-initramfs.cpio.gz
#   - payload.tar.zst (msh, boot script, daemons, drivers, chip, Mesa Venus/Zink, overlay, calls.h)
#   - runtime-manifest.json
#
# Usage:
#   guest/runtime/package_guest_runtime.sh \
#     --kernels-dir <dir-with-Image-and-initramfs> \
#     --stage-dir <stage2-build-dir> \
#     --out-dir <external-output-dir> \
#     [--maintenance-initramfs <path/to/maintenance-initramfs.cpio.gz>] \
#     [--include-lvp]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

KERNELS_DIR=""
MAINT_INITRAMFS=""
STAGE_DIR=""
OUT_DIR=""
INCLUDE_LVP=0

usage() {
    cat <<'EOF'
Usage: package_guest_runtime.sh [options]

Assembles a self-contained GuestRuntime bundle outside the git repository.

Options:
  --kernels-dir <dir>              Directory containing Image, initramfs.cpio.gz,
                                   and maintenance-initramfs.cpio.gz (required)
  --maintenance-initramfs <path>   Override path to maintenance-initramfs.cpio.gz
                                   (default: <kernels-dir>/maintenance-initramfs.cpio.gz)
  --stage-dir <dir>                Built guest runtime/drivers/chip/mesa staging dir (required)
  --out-dir <dir>                  Output directory for GuestRuntime files (required, outside git)
  --include-lvp                    Include ~70 MB libvulkan_lvp.so software fallback (default: OFF)
  -h, --help                       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --kernels-dir)           KERNELS_DIR="$2"; shift 2 ;;
        --maintenance-initramfs) MAINT_INITRAMFS="$2"; shift 2 ;;
        --stage-dir)             STAGE_DIR="$2"; shift 2 ;;
        --out-dir)               OUT_DIR="$2"; shift 2 ;;
        --include-lvp)           INCLUDE_LVP=1; shift ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

[[ -n "$KERNELS_DIR" ]] || { echo "error: --kernels-dir is required" >&2; exit 2; }
[[ -n "$STAGE_DIR" ]]   || { echo "error: --stage-dir is required" >&2; exit 2; }
[[ -n "$OUT_DIR" ]]     || { echo "error: --out-dir is required" >&2; exit 2; }

KERNELS_DIR="$(cd "$KERNELS_DIR" && pwd)"
STAGE_DIR="$(cd "$STAGE_DIR" && pwd)"
if [[ -z "$MAINT_INITRAMFS" ]]; then
    MAINT_INITRAMFS="$KERNELS_DIR/maintenance-initramfs.cpio.gz"
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

# Guard: never emit large binary runtime artifacts inside a git working tree.
check_cur="$OUT_DIR"
while [[ "$check_cur" != "/" ]]; do
    if [[ -e "$check_cur/.git" ]]; then
        echo "error: refusing to write GuestRuntime inside a git repository: $OUT_DIR" >&2
        exit 2
    fi
    check_cur="$(dirname "$check_cur")"
done

ZSTD_BIN="$(command -v zstd || true)"
if [[ -z "$ZSTD_BIN" ]]; then
    for cand in /opt/homebrew/bin/zstd /usr/local/bin/zstd; do
        if [[ -x "$cand" ]]; then
            ZSTD_BIN="$cand"
            break
        fi
    done
fi
[[ -n "$ZSTD_BIN" ]] || { echo "error: zstd is required to pack payload.tar.zst" >&2; exit 1; }

sha256_of() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        sha256sum "$1" | awk '{print $1}'
    fi
}

file_size_of() {
    if stat -f '%z' "$1" >/dev/null 2>&1; then
        stat -f '%z' "$1"
    else
        stat -c '%s' "$1"
    fi
}

# Verify required input artifacts exist.
for req in \
    "$KERNELS_DIR/Image" \
    "$KERNELS_DIR/initramfs.cpio.gz" \
    "$MAINT_INITRAMFS" \
    "$STAGE_DIR/runtime/msh" \
    "$STAGE_DIR/runtime/msh.entry" \
    "$STAGE_DIR/drivers/bin/hdfload" \
    "$STAGE_DIR/drivers/bin/msh_zone" \
    "$STAGE_DIR/drivers/bin/msh_follow" \
    "$STAGE_DIR/drivers/bin/libteec.so" \
    "$STAGE_DIR/drivers/bin/libmsh_recovery.so" \
    "$STAGE_DIR/drivers/vendor/lib64/passthrough/vulkan.msh.so" \
    "$STAGE_DIR/drivers/vendor/lib64/libdisplay_composer_vdi_impl.z.so" \
    "$STAGE_DIR/drivers/vendor/lib64/passthrough/indirect/libdisplay_buffer_vdi_impl.z.so" \
    "$STAGE_DIR/chip/out/libhuks_ca_hdi.z.so" \
    "$STAGE_DIR/chip/out/libpin_auth_interface_service_3.0.z.so" \
    "$STAGE_DIR/chip/out/libuser_auth_interface_service_4.1.z.so" \
    "$STAGE_DIR/chip/out/libuser_auth_tee.z.so" \
    "$STAGE_DIR/mesa/out/libvulkan_virtio.so" \
    "$STAGE_DIR/mesa/out/gles/libEGL_impl.so" \
    "$REPO_ROOT/guest/runtime/macmony-boot.sh" \
    "$REPO_ROOT/runtime/calls.h" \
    "$REPO_ROOT/overlay/empty.cfg" \
    "$REPO_ROOT/overlay/masked" \
    "$REPO_ROOT/overlay/vendor_etc/fstab.msh" \
    "$REPO_ROOT/overlay/vendor_etc/init.msh.cfg"; do
    [[ -f "$req" ]] || { echo "error: missing required artifact: $req" >&2; exit 1; }
done

if [[ "$INCLUDE_LVP" -eq 1 && ! -f "$STAGE_DIR/mesa/out/libvulkan_lvp.so" ]]; then
    echo "error: --include-lvp specified but $STAGE_DIR/mesa/out/libvulkan_lvp.so is missing" >&2
    exit 1
fi

TMP_STAGE="$(mktemp -d /tmp/macmony-guest-runtime-pkg.XXXXXX)"
trap 'rm -rf "$TMP_STAGE"' EXIT

PAY="$TMP_STAGE/payload"
mkdir -p \
    "$PAY/drivers/bin" \
    "$PAY/drivers/vendor/lib64" \
    "$PAY/drivers/system/lib64" \
    "$PAY/chip/out" \
    "$PAY/mesa/out/gles" \
    "$PAY/overlay/vendor_etc" \
    "$PAY/overlay/multimodalinput" \
    "$PAY/runtime"

# Top-level runtime binaries & scripts
cp -f "$STAGE_DIR/runtime/msh" "$PAY/msh"
chmod 0755 "$PAY/msh"
cp -f "$STAGE_DIR/runtime/msh.entry" "$PAY/msh.entry"
chmod 0644 "$PAY/msh.entry"
cp -f "$REPO_ROOT/guest/runtime/macmony-boot.sh" "$PAY/macmony-boot.sh"
chmod 0755 "$PAY/macmony-boot.sh"

for root_bin in macmony_inputd macmony_sideloadd; do
    if [[ -f "$STAGE_DIR/drivers/bin/$root_bin" ]]; then
        cp -f "$STAGE_DIR/drivers/bin/$root_bin" "$PAY/$root_bin"
        chmod 0755 "$PAY/$root_bin"
    fi
done

# Drivers (bin, vendor/lib64 tree, system/lib64)
for bin in hdfload msh_zone msh_follow venus_smoke zink_egl_smoke \
           macmony_clipd macmony_pointerd macmony_sysd audio_alsa_smoke net_smoke \
           libteec.so libmsh_recovery.so; do
    if [[ -f "$STAGE_DIR/drivers/bin/$bin" ]]; then
        cp -f "$STAGE_DIR/drivers/bin/$bin" "$PAY/drivers/bin/$bin"
    fi
done
cp -R "$STAGE_DIR/drivers/vendor/lib64/." "$PAY/drivers/vendor/lib64/"
if [[ -f "$STAGE_DIR/drivers/system/lib64/libluminance_ext.z.so" ]]; then
    cp -f "$STAGE_DIR/drivers/system/lib64/libluminance_ext.z.so" "$PAY/drivers/system/lib64/libluminance_ext.z.so"
fi

# Software security chip HDI libraries
cp -f "$STAGE_DIR/chip/out/libhuks_ca_hdi.z.so" \
      "$STAGE_DIR/chip/out/libpin_auth_interface_service_3.0.z.so" \
      "$STAGE_DIR/chip/out/libuser_auth_interface_service_4.1.z.so" \
      "$STAGE_DIR/chip/out/libuser_auth_tee.z.so" \
      "$PAY/chip/out/"

# Mesa Venus + Zink/EGL + deps (omit ~70 MB libvulkan_lvp.so unless --include-lvp)
for f in "$STAGE_DIR/mesa/out"/lib*.so*; do
    [[ -f "$f" ]] || continue
    base="$(basename "$f")"
    if [[ "$base" == "libvulkan_lvp.so" && "$INCLUDE_LVP" -eq 0 ]]; then
        continue
    fi
    cp -f "$f" "$PAY/mesa/out/$base"
done
for f in "$STAGE_DIR/mesa/out/gles"/*_impl.so "$STAGE_DIR/mesa/out/gles"/libgallium*.so; do
    [[ -f "$f" ]] || continue
    cp -f "$f" "$PAY/mesa/out/gles/$(basename "$f")"
done

# Overlays & syscall table
cp -f "$REPO_ROOT/overlay/cmdline" "$PAY/overlay/cmdline"
cp -f "$REPO_ROOT/overlay/empty.cfg" "$PAY/overlay/empty.cfg"
cp -f "$REPO_ROOT/overlay/masked" "$PAY/overlay/masked"
cp -f "$REPO_ROOT/overlay/vendor_etc/fstab.msh" "$PAY/overlay/vendor_etc/fstab.msh"
cp -f "$REPO_ROOT/overlay/vendor_etc/init.msh.cfg" "$PAY/overlay/vendor_etc/init.msh.cfg"
for f in "$REPO_ROOT/overlay/multimodalinput"/*.json; do
    [[ -f "$f" ]] || continue
    cp -f "$f" "$PAY/overlay/multimodalinput/$(basename "$f")"
done
cp -f "$REPO_ROOT/runtime/calls.h" "$PAY/runtime/calls.h"

# Strip any macOS metadata files and normalize mtimes for reproducible runtimeVersion hashing.
find "$PAY" \( -name '.DS_Store' -o -name '._*' \) -delete
find "$PAY" -exec touch -h -t 202501010000.00 {} +

FILE_LIST="$TMP_STAGE/files.txt"
(cd "$PAY" && find . -mindepth 1 \( -type f -o -type l \) | sed 's|^\./||' | LC_ALL=C sort) > "$FILE_LIST"

TAR_TMP="$TMP_STAGE/payload.tar"
if tar --version 2>&1 | grep -qi bsdtar; then
    COPYFILE_DISABLE=1 tar --format ustar --no-xattrs --no-mac-metadata \
        --uid 0 --gid 0 --uname root --gname root \
        -cf "$TAR_TMP" -C "$PAY" -T "$FILE_LIST"
else
    tar --format=ustar --owner=0 --group=0 --numeric-owner \
        -cf "$TAR_TMP" -C "$PAY" -T "$FILE_LIST"
fi

"$ZSTD_BIN" -19 -f --quiet "$TAR_TMP" -o "$OUT_DIR/payload.tar.zst"

# Copy kernel & initramfs artifacts
cp -f "$KERNELS_DIR/Image" "$OUT_DIR/Image"
cp -f "$KERNELS_DIR/initramfs.cpio.gz" "$OUT_DIR/initramfs.cpio.gz"
cp -f "$MAINT_INITRAMFS" "$OUT_DIR/maintenance-initramfs.cpio.gz"

# Compute digests and write runtime-manifest.json
PAYLOAD_SHA="$(sha256_of "$OUT_DIR/payload.tar.zst")"
PAYLOAD_BYTES="$(file_size_of "$OUT_DIR/payload.tar.zst")"
KERNEL_SHA="$(sha256_of "$OUT_DIR/Image")"
INITRAMFS_SHA="$(sha256_of "$OUT_DIR/initramfs.cpio.gz")"
MAINT_INITRAMFS_SHA="$(sha256_of "$OUT_DIR/maintenance-initramfs.cpio.gz")"
RUNTIME_VERSION="${PAYLOAD_SHA:0:16}"
BUILT_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

cat > "$OUT_DIR/runtime-manifest.json" <<EOF
{
  "schemaVersion": 1,
  "runtimeVersion": "${RUNTIME_VERSION}",
  "payloadSha256": "${PAYLOAD_SHA}",
  "payloadBytes": ${PAYLOAD_BYTES},
  "kernelSha256": "${KERNEL_SHA}",
  "initramfsSha256": "${INITRAMFS_SHA}",
  "maintenanceInitramfsSha256": "${MAINT_INITRAMFS_SHA}",
  "builtAt": "${BUILT_AT}"
}
EOF

echo "GuestRuntime packaged cleanly -> $OUT_DIR"
ls -lh "$OUT_DIR/Image" "$OUT_DIR/initramfs.cpio.gz" "$OUT_DIR/maintenance-initramfs.cpio.gz" \
       "$OUT_DIR/payload.tar.zst" "$OUT_DIR/runtime-manifest.json"
cat "$OUT_DIR/runtime-manifest.json"
