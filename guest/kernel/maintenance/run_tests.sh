#!/usr/bin/env bash
# Build and run host C++20 unit tests for macmony_maint with ASan + UBSan.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

CXX="${CXX:-clang++}"
INC_FLAGS=()
LIB_FLAGS=()

detect_prefix() {
    local pkg="$1"
    if command -v brew >/dev/null 2>&1; then
        local p
        p="$(brew --prefix "$pkg" 2>/dev/null || true)"
        if [[ -n "$p" && -d "$p/include" ]]; then
            printf '%s\n' "$p"
            return 0
        fi
    fi
    for cand in "/opt/homebrew/opt/$pkg" "/usr/local/opt/$pkg"; do
        if [[ -d "$cand/include" ]]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

if OPENSSL_PREFIX="$(detect_prefix openssl@3 || detect_prefix openssl || true)" && [[ -n "$OPENSSL_PREFIX" ]]; then
    INC_FLAGS+=("-I${OPENSSL_PREFIX}/include")
    LIB_FLAGS+=("-L${OPENSSL_PREFIX}/lib" "-Wl,-rpath,${OPENSSL_PREFIX}/lib")
fi

if ZSTD_PREFIX="$(detect_prefix zstd || true)" && [[ -n "$ZSTD_PREFIX" ]]; then
    INC_FLAGS+=("-I${ZSTD_PREFIX}/include")
    LIB_FLAGS+=("-L${ZSTD_PREFIX}/lib" "-Wl,-rpath,${ZSTD_PREFIX}/lib")
fi

BIN="$(mktemp /tmp/test_macmony_maint.XXXXXX)"
trap 'rm -f "$BIN"' EXIT

"$CXX" -std=c++20 -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
    -Wall -Wextra -Werror \
    "${INC_FLAGS[@]}" \
    "$SCRIPT_DIR/maint_core.cc" \
    "$SCRIPT_DIR/test_macmony_maint.cc" \
    "${LIB_FLAGS[@]}" \
    -lz -lzstd -lcrypto \
    -o "$BIN"

export TEST_PATCH_MUSL_PY="$REPO_ROOT/guest/runtime/patch_musl.py"
export TEST_REAL_CALLS="$REPO_ROOT/runtime/calls.h"
export TEST_REAL_INIT_CFG="$REPO_ROOT/overlay/vendor_etc/init.msh.cfg"

"$BIN"

python3 "$REPO_ROOT/guest/runtime/tests/test_staging_parity.py" -v
