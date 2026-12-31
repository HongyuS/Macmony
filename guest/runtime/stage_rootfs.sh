#!/usr/bin/env bash
# Stage built guest runtime, VDI drivers, software security chip, Mesa
# (lavapipe + Zink/EGL), overlay configs, /dev/msh_tee secrets, patched
# ld-musl-aarch64.so.1, and /macmony-boot.sh into a case-sensitive ext4
# rootfs image inside OrbStack.
#
# Usage:
#   guest/runtime/stage_rootfs.sh \
#     --stage-dir <stage1-build-dir> \
#     --rootfs <path/to/rootfs.ext4> \
#     [--from-base <path/to/rootfs.base.ext4> | --update-in-place] \
#     [--vk-icd /vendor/lib64/passthrough/libvulkan_lvp.so] \
#     [--disp-port 5000]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

STAGE_DIR="${MACMONY_STAGE1_DIR:-}"
ROOTFS_IMG=""
BASE_IMG=""
UPDATE_IN_PLACE="0"
VK_ICD="/vendor/lib64/passthrough/libvulkan_lvp.so"
DISP_PORT="5000"
IMAGE_TAG="macmony-guest-runtime-builder:alpine3.25"

while [ $# -gt 0 ]; do
    case "$1" in
        --stage-dir)       STAGE_DIR="$2"; shift 2 ;;
        --rootfs)          ROOTFS_IMG="$2"; shift 2 ;;
        --from-base)       BASE_IMG="$2"; shift 2 ;;
        --update-in-place) UPDATE_IN_PLACE="1"; shift ;;
        --vk-icd)          VK_ICD="$2"; shift 2 ;;
        --disp-port)       DISP_PORT="$2"; shift 2 ;;
        --image)           IMAGE_TAG="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,12p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

[ -n "$STAGE_DIR" ] || { echo "error: --stage-dir required" >&2; exit 2; }
[ -n "$ROOTFS_IMG" ] || { echo "error: --rootfs required" >&2; exit 2; }
if [ "$UPDATE_IN_PLACE" = "1" ] && [ -n "$BASE_IMG" ]; then
    echo "error: --update-in-place cannot be combined with --from-base (would overwrite user data)" >&2
    exit 2
fi
STAGE_DIR="$(cd "$STAGE_DIR" && pwd)"

if command -v lsof >/dev/null 2>&1; then
    for check_path in "$ROOTFS_IMG" "${ROOTFS_IMG}.lock"; do
        if [ -e "$check_path" ] && IN_USE="$(lsof "$check_path" 2>/dev/null)" && [ -n "$IN_USE" ]; then
            echo "error: refusing to stage onto $ROOTFS_IMG while $check_path is open by another process (would corrupt ext4):" >&2
            echo "$IN_USE" >&2
            exit 1
        fi
    done
fi

if [ -n "$BASE_IMG" ]; then
    [ -f "$BASE_IMG" ] || { echo "error: --from-base not found: $BASE_IMG" >&2; exit 2; }
    mkdir -p "$(dirname "$ROOTFS_IMG")"
    rm -f "$ROOTFS_IMG"
    if [ "$(uname)" = "Darwin" ]; then
        cp -c "$BASE_IMG" "$ROOTFS_IMG"
    else
        cp --reflink=auto "$BASE_IMG" "$ROOTFS_IMG"
    fi
    echo "[stage_rootfs] cloned $BASE_IMG -> $ROOTFS_IMG"
fi

[ -f "$ROOTFS_IMG" ] || { echo "error: rootfs image not found: $ROOTFS_IMG" >&2; exit 2; }
ROOTFS_DIR="$(cd "$(dirname "$ROOTFS_IMG")" && pwd)"
ROOTFS_NAME="$(basename "$ROOTFS_IMG")"

case "$ROOTFS_DIR" in
    "$REPO_ROOT"|"$REPO_ROOT"/*)
        echo "error: --rootfs ($ROOTFS_DIR) must be outside the git repository ($REPO_ROOT)" >&2
        exit 2
        ;;
esac

for req in \
    "$STAGE_DIR/runtime/msh" \
    "$STAGE_DIR/runtime/msh.entry" \
    "$STAGE_DIR/drivers/vendor/lib64/passthrough/vulkan.msh.so" \
    "$STAGE_DIR/drivers/vendor/lib64/libdisplay_composer_vdi_impl.z.so" \
    "$STAGE_DIR/drivers/vendor/lib64/passthrough/indirect/libdisplay_buffer_vdi_impl.z.so" \
    "$STAGE_DIR/chip/out/libhuks_ca_hdi.z.so" \
    "$STAGE_DIR/chip/out/libpin_auth_interface_service_3.0.z.so" \
    "$STAGE_DIR/chip/out/libuser_auth_interface_service_4.1.z.so" \
    "$STAGE_DIR/chip/out/libuser_auth_tee.z.so" \
    "$STAGE_DIR/mesa/out/libvulkan_lvp.so" \
    "$STAGE_DIR/mesa/out/gles/libEGL_impl.so"; do
    [ -f "$req" ] || { echo "error: missing stage1 artifact: $req" >&2; exit 1; }
done

echo "[stage_rootfs] staging $STAGE_DIR onto $ROOTFS_DIR/$ROOTFS_NAME..."

docker run --rm --privileged --platform linux/arm64 \
    -v "$REPO_ROOT:/repo:ro" \
    -v "$STAGE_DIR:/stage:ro" \
    -v "$ROOTFS_DIR:/img" \
    -e "ROOTFS_NAME=$ROOTFS_NAME" \
    -e "VK_ICD=$VK_ICD" \
    -e "DISP_PORT=$DISP_PORT" \
    -e "UPDATE_IN_PLACE=$UPDATE_IN_PLACE" \
    "$IMAGE_TAG" bash /repo/guest/runtime/stage_rootfs_inner.sh

echo "[stage_rootfs] DONE: $ROOTFS_DIR/$ROOTFS_NAME staged cleanly"
