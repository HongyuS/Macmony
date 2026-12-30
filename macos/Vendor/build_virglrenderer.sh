#!/usr/bin/env bash
set -euo pipefail

# Build upstream virglrenderer with in-process Venus Vulkan support for macOS ARM64.
# No OpenGL/EGL/GBM (vrend=false); Vulkan loader is resolved dynamically at runtime.

VIRGL_REPO="${VIRGL_REPO:-https://gitlab.freedesktop.org/virgl/virglrenderer.git}"
VIRGL_COMMIT="${VIRGL_COMMIT:-605ec0aa315efe8d703a391f81de7b627c7bf986}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PREFIX="${MACMONY_VIRGL_PREFIX:-${MACOS_DIR}/.build/vendor/virglrenderer}"
WORK_DIR="${MACMONY_VIRGL_BUILD_DIR:-${MACOS_DIR}/.build/vendor/work}"
PATCH_DIR="${SCRIPT_DIR}/patches"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--prefix DIR] [--work-dir DIR] [--clean]

Builds virglrenderer (Venus-only, in-process threaded render server) natively
for Apple Silicon macOS.

Options:
  --prefix DIR    Install prefix (default: macos/.build/vendor/virglrenderer)
  --work-dir DIR  Source/build scratch directory (default: macos/.build/vendor/work)
  --clean         Remove existing build directory before configuring
EOF
}

CLEAN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix) PREFIX="$2"; shift 2 ;;
        --work-dir) WORK_DIR="$2"; shift 2 ;;
        --clean) CLEAN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

for tool in git meson ninja python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Missing required build tool: $tool (install via Homebrew)" >&2
        exit 1
    fi
done

mkdir -p "$WORK_DIR" "$PREFIX"
SRC_DIR="${WORK_DIR}/virglrenderer"
BUILD_DIR="${SRC_DIR}/build"
VENV_DIR="${WORK_DIR}/venv"

# Ensure Python mako module is available for venus-protocol code generation.
PYTHON_PATH_PREFIX=""
if ! python3 -c "import mako" >/dev/null 2>&1; then
    if [[ ! -x "${VENV_DIR}/bin/python3" ]]; then
        python3 -m venv "$VENV_DIR"
        "${VENV_DIR}/bin/pip" install --quiet mako
    fi
    PYTHON_PATH_PREFIX="${VENV_DIR}/bin:"
fi

if [[ ! -d "${SRC_DIR}/.git" ]]; then
    git clone --filter=blob:none "$VIRGL_REPO" "$SRC_DIR"
fi

git -C "$SRC_DIR" fetch --quiet origin "$VIRGL_COMMIT" || true
git -C "$SRC_DIR" checkout --quiet "$VIRGL_COMMIT"

if [[ -d "$PATCH_DIR" ]]; then
    shopt -s nullglob
    for patch in "${PATCH_DIR}"/*.patch; do
        if git -C "$SRC_DIR" apply --check "$patch" >/dev/null 2>&1; then
            git -C "$SRC_DIR" apply "$patch"
        fi
    done
    shopt -u nullglob
fi

if [[ "$CLEAN" -eq 1 ]]; then
    rm -rf "$BUILD_DIR"
fi

PKG_PATHS=""
for dir in "${VULKAN_SDK:-}/lib/pkgconfig" "/usr/local/lib/pkgconfig" "/opt/homebrew/lib/pkgconfig"; do
    if [[ -d "$dir" ]]; then
        PKG_PATHS="${PKG_PATHS:+${PKG_PATHS}:}${dir}"
    fi
done

MESON_LINK_ARGS="['-Wl,-rpath,@loader_path']"

if [[ ! -f "${BUILD_DIR}/build.ninja" ]]; then
    PATH="${PYTHON_PATH_PREFIX}${PATH}" \
    PKG_CONFIG_PATH="${PKG_PATHS}${PKG_CONFIG_PATH:+:${PKG_CONFIG_PATH}}" \
    meson setup "$BUILD_DIR" "$SRC_DIR" \
        --prefix="$PREFIX" \
        -Dvrend=false \
        -Dvenus=true \
        -Drender-server-mode=thread \
        -Drender-server-worker=thread \
        -Dvulkan-dload=true \
        -Dunstable-apis=true \
        -Dc_link_args="$MESON_LINK_ARGS" \
        --default-library=both
else
    PATH="${PYTHON_PATH_PREFIX}${PATH}" \
    meson configure "$BUILD_DIR" --prefix="$PREFIX" -Dc_link_args="$MESON_LINK_ARGS"
fi

PATH="${PYTHON_PATH_PREFIX}${PATH}" ninja -C "$BUILD_DIR" install

DYLIB="${PREFIX}/lib/libvirglrenderer.1.dylib"
if [[ -f "$DYLIB" ]]; then
    chmod 755 "$DYLIB"
    install_name_tool -id "@rpath/libvirglrenderer.1.dylib" "$DYLIB"

    # Strip any build-machine, Vulkan SDK, or Homebrew rpaths so the dylib stays relocatable.
    HAS_LOADER_RPATH=0
    while IFS= read -r rpath; do
        [[ -z "$rpath" ]] && continue
        if [[ "$rpath" == "@loader_path" ]]; then
            HAS_LOADER_RPATH=1
        else
            install_name_tool -delete_rpath "$rpath" "$DYLIB"
        fi
    done < <(otool -l "$DYLIB" | awk '/cmd LC_RPATH/{f=1} f && /path /{print $2; f=0}')

    if [[ "$HAS_LOADER_RPATH" -eq 0 ]]; then
        install_name_tool -add_rpath "@loader_path" "$DYLIB"
    fi

    # Modifying Mach-O load commands invalidates the linker's ad-hoc signature on arm64 macOS.
    codesign --force --sign - "$DYLIB" >/dev/null
fi

echo "Installed virglrenderer Venus to: ${PREFIX}"
ls -la "${DYLIB}" "${PREFIX}/include/virgl/virglrenderer.h"
otool -L "${DYLIB}"
otool -l "${DYLIB}" | awk '/cmd LC_RPATH/{f=1} f && /path /{print "  rpath: " $2; f=0}'
