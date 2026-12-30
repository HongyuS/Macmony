#!/bin/sh
# Populate an isolated aarch64-linux-musl sysroot inside $OUT/sysroot from
# the Alpine aarch64 container's system headers, clang resource headers,
# musl libc (with HarmonyOS SONAME=libc.so), and Vulkan headers.
# If OHOS_LIBC points to an unpacked HarmonyOS ld-musl-aarch64.so.1, that
# binary is used directly; otherwise Alpine's musl is patched to SONAME=libc.so.
# Runs inside the builder container.
set -eu

OUT="${1:?usage: build_sysroot.sh <out_dir>}"
SYSROOT="$OUT/sysroot"
OHOS_LIBC="${OHOS_LIBC:-}"

STAMP="alpine-libc-soname"
if [ -n "$OHOS_LIBC" ] && [ -f "$OHOS_LIBC" ]; then
    STAMP="ohos-libc"
fi

if [ -f "$SYSROOT/.ready" ] && [ "$(cat "$SYSROOT/.ready")" = "$STAMP" ]; then
    echo "[sysroot] already prepared ($STAMP) at $SYSROOT"
    exit 0
fi

rm -rf "$SYSROOT"
mkdir -p "$SYSROOT/lib" "$SYSROOT/vulkan"

cp -a /usr/include "$SYSROOT/include"
cp -a "$(clang -print-resource-dir)/include" "$SYSROOT/cl"
if [ "$STAMP" = "ohos-libc" ]; then
    cp -L "$OHOS_LIBC" "$SYSROOT/lib/libc.so"
else
    cp -L /lib/ld-musl-aarch64.so.1 "$SYSROOT/lib/libc.so"
    patchelf --set-soname libc.so "$SYSROOT/lib/libc.so"
fi
cp -a /usr/include/vulkan /usr/include/vk_video "$SYSROOT/vulkan/"

echo "$STAMP" > "$SYSROOT/.ready"
echo "[sysroot] ready ($STAMP): $(readelf -d "$SYSROOT/lib/libc.so" | grep SONAME)"
