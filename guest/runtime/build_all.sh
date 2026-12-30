#!/usr/bin/env bash
# Reproducible OrbStack/Docker aarch64-linux-musl build pipeline for the
# HarmonyOS guest runtime, VDI drivers, software security chip, and Mesa
# (lavapipe + virtio Venus + zink/EGL).
#
# Usage:
#   guest/runtime/build_all.sh --out-dir <build-dir> [--ohos-rootfs <dir>] [--only sysroot,runtime,drivers,chip,mesa] [--mesa-target all|zink|lvp|virtio] [--log-dir <dir>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

OUT_DIR="${MACMONY_STAGE1_DIR:-}"
OHOS_ROOTFS="${MACMONY_OHOS_ROOTFS:-}"
LOG_DIR=""
ONLY="sysroot,runtime,drivers,chip,mesa"
MESA_TARGET="all"
IMAGE_TAG="macmony-guest-runtime-builder:alpine3.25"

while [ $# -gt 0 ]; do
    case "$1" in
        --out-dir)     OUT_DIR="$2"; shift 2 ;;
        --ohos-rootfs) OHOS_ROOTFS="$2"; shift 2 ;;
        --log-dir)     LOG_DIR="$2"; shift 2 ;;
        --only)        ONLY="$2"; shift 2 ;;
        --mesa-target) MESA_TARGET="$2"; shift 2 ;;
        --image)       IMAGE_TAG="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,8p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [ -z "$OUT_DIR" ]; then
    echo "error: specify --out-dir <dir> or set MACMONY_STAGE1_DIR" >&2
    exit 2
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

# Guard against writing build outputs inside the git repository
case "$OUT_DIR" in
    "$REPO_ROOT"|"$REPO_ROOT"/*)
        echo "error: --out-dir ($OUT_DIR) must be outside the git repository ($REPO_ROOT)" >&2
        exit 2
        ;;
esac

if [ -n "$LOG_DIR" ]; then
    mkdir -p "$LOG_DIR"
    LOG_DIR="$(cd "$LOG_DIR" && pwd)"
fi

has_stage() {
    case ",$ONLY," in
        *",$1,"*) return 0 ;;
        *)        return 1 ;;
    esac
}

run_logged() {
    local stage="$1"
    shift
    if [ -n "$LOG_DIR" ]; then
        local logfile="$LOG_DIR/stage1-${stage}.log"
        echo "=== [$stage] running (log: $logfile) ==="
        if "$@" > "$logfile" 2>&1; then
            tail -n 10 "$logfile"
        else
            echo "=== [$stage] FAILED (tail of $logfile) ===" >&2
            tail -n 40 "$logfile" >&2
            return 1
        fi
    else
        echo "=== [$stage] running ==="
        "$@"
    fi
}

echo "[build_all] repo=$REPO_ROOT out=$OUT_DIR stages=$ONLY"
run_logged docker-image docker build --platform linux/arm64 -t "$IMAGE_TAG" "$SCRIPT_DIR"

DOCKER_EXTRA_ARGS=()
if [ -n "$OHOS_ROOTFS" ]; then
    OHOS_LIBC_HOST="$OHOS_ROOTFS/system/lib/ld-musl-aarch64.so.1"
    [ -f "$OHOS_LIBC_HOST" ] || OHOS_LIBC_HOST="$OHOS_ROOTFS/root/system/lib/ld-musl-aarch64.so.1"
    if [ -f "$OHOS_LIBC_HOST" ]; then
        OHOS_LIBC_HOST="$(cd "$(dirname "$OHOS_LIBC_HOST")" && pwd)/$(basename "$OHOS_LIBC_HOST")"
        DOCKER_EXTRA_ARGS+=(-v "$OHOS_LIBC_HOST:/ohos-libc.so:ro" -e "OHOS_LIBC=/ohos-libc.so")
    else
        echo "warning: --ohos-rootfs did not contain system/lib/ld-musl-aarch64.so.1; falling back to Alpine musl with SONAME=libc.so" >&2
    fi
fi

DOCKER_BASE=(
    docker run --rm --platform linux/arm64
    -v "$REPO_ROOT:/repo:ro"
    -v "$OUT_DIR:/out"
    -e "MESA_COMMIT=${MESA_COMMIT:-3942883ac0861246d0e275082177530b51612afc}"
    ${DOCKER_EXTRA_ARGS[@]+"${DOCKER_EXTRA_ARGS[@]}"}
    "$IMAGE_TAG"
)

if has_stage sysroot; then
    run_logged sysroot "${DOCKER_BASE[@]}" sh /repo/guest/runtime/build_sysroot.sh /out
fi

if has_stage runtime; then
    run_logged runtime "${DOCKER_BASE[@]}" sh /repo/guest/runtime/build_runtime.sh /repo /out
fi

if has_stage drivers; then
    run_logged drivers "${DOCKER_BASE[@]}" sh /repo/guest/runtime/build_drivers.sh /repo /out
fi

if has_stage chip; then
    run_logged chip "${DOCKER_BASE[@]}" bash /repo/guest/runtime/build_chip.sh /repo /out
fi

if has_stage mesa; then
    run_logged mesa "${DOCKER_BASE[@]}" sh /repo/guest/runtime/build_mesa.sh /repo /out "$MESA_TARGET"
fi

echo "[build_all] DONE: outputs under $OUT_DIR"
