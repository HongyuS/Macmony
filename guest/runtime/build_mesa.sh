#!/bin/sh
# Build guest Mesa lavapipe (libvulkan_lvp.so, software Vulkan ICD with static
# LLVM + static libstdc++), Mesa Venus (libvulkan_virtio.so, virtio-gpu Vulkan
# ICD using venus-protocol), and Mesa Zink + HarmonyOS EGL/GLES
# (libEGL_impl.so, libGLESv1/2/3_impl.so, libgallium-*.so) into $OUT/mesa/out
# without writing inside the source repository.
# Runs inside the native aarch64-linux-musl Alpine builder container.
set -eu

REPO="${1:?usage: build_mesa.sh <repo_dir> <out_dir> [lvp|virtio|zink|all]}"
OUT="${2:?usage: build_mesa.sh <repo_dir> <out_dir> [lvp|virtio|zink|all]}"
TARGET="${3:-all}"

MESA_COMMIT="${MESA_COMMIT:-3942883ac0861246d0e275082177530b51612afc}"
MESA_REPO_URL="${MESA_REPO_URL:-https://gitlab.freedesktop.org/mesa/mesa.git}"
VENUS_PROTOCOL_TAG="${VENUS_PROTOCOL_TAG:-v1.1.3}"
VENUS_PROTOCOL_URL="${VENUS_PROTOCOL_URL:-https://gitlab.freedesktop.org/virgl/venus-protocol.git}"

S="$OUT/sysroot"
[ -d "$S/include" ] || { echo "[mesa] missing sysroot at $S" >&2; exit 1; }

W="$OUT/mesa"
SRC="$W/src"
DEST="$W/out"
mkdir -p "$W/lib" "$DEST/gles"

# 1. Fetch & patch Mesa at the pinned commit (cached in $SRC)
if [ ! -f "$SRC/.patched-$MESA_COMMIT" ]; then
    echo "[mesa] fetching Mesa commit $MESA_COMMIT..."
    rm -rf "$SRC" "$W/git"
    if [ -n "${MESA_LOCAL_GIT:-}" ] && [ -d "${MESA_LOCAL_GIT}" ]; then
        mkdir -p "$SRC"
        git -C "$MESA_LOCAL_GIT" archive "$MESA_COMMIT" | tar -xf - -C "$SRC"
    else
        git init -q "$W/git"
        git -C "$W/git" remote add origin "$MESA_REPO_URL"
        git -C "$W/git" fetch --depth 1 origin "$MESA_COMMIT"
        mkdir -p "$SRC"
        git -C "$W/git" archive "$MESA_COMMIT" | tar -xf - -C "$SRC"
        rm -rf "$W/git"
    fi
    patch -s -p1 -d "$SRC" < "$REPO/drivers/mesa/mesa.patch"
    touch "$SRC/.patched-$MESA_COMMIT"
    echo "[mesa] patched Mesa $MESA_COMMIT ready"
fi

# 2. Build Zink + HarmonyOS EGL/GLES (matches drivers/mesa/mesa.sh: no LLVM,
#    uses cxxshim/cxxgl so output depends only on musl libc.so)
if [ "$TARGET" = "all" ] || [ "$TARGET" = "zink" ]; then
    echo "[mesa] building Zink + HarmonyOS EGL/GLES..."
    CXXDIR="$(ls -d "$S"/include/c++/* | head -1)"
    CXXARCH="$(dirname "$(ls -d "$CXXDIR"/*/bits/c++config.h | head -1)")"
    CXXARCH="$(dirname "$CXXARCH")"

    for x in cxx:cxxshim cxx_gl:cxxgl; do
        src_cc="$REPO/drivers/mesa/${x%:*}.cc"
        lib_name="${x#*:}"
        clang++ -target aarch64-linux-musl -nostdinc -nostdinc++ \
            -isystem "$CXXDIR" -isystem "$CXXARCH" -isystem "$S/cl" -isystem "$S/include" \
            -mno-outline-atomics -O2 -fPIC -fno-exceptions -fno-rtti -fvisibility=hidden \
            -std=c++20 -Wno-everything -D_GNU_SOURCE \
            -c "$src_cc" -o "$W/lib/${x%:*}.o"
        ar csr "$W/lib/lib${lib_name}.a" "$W/lib/${x%:*}.o"
    done

    C_ARGS="'-nostdinc','-isystem','$S/cl','-isystem','$S/include','-mno-outline-atomics','-D_GNU_SOURCE','-Wno-everything','-DMSH_OHOS','-DVK_USE_PLATFORM_OHOS'"
    CPP_ARGS="'-nostdinc','-nostdinc++','-isystem','$CXXDIR','-isystem','$CXXARCH','-isystem','$S/cl','-isystem','$S/include','-mno-outline-atomics','-D_GNU_SOURCE','-Wno-everything','-DMSH_OHOS','-DVK_USE_PLATFORM_OHOS'"
    L_ARGS="'-nostdlib','-fuse-ld=lld','-L$W/lib','-L$S/lib','-lcxxshim','-lcxxgl','-lc','-Wl,-z,max-page-size=16384','-Wl,--undefined-version','-Wl,--build-id=sha1','-Wl,--error-limit=0'"

    cat > "$W/zink-cross.ini" <<EOF
[binaries]
c = ['clang','-target','aarch64-linux-musl']
cpp = ['clang++','-target','aarch64-linux-musl']
ar = 'ar'
strip = 'strip'
pkg-config = 'false'
[built-in options]
c_args = [$C_ARGS]
cpp_args = [$CPP_ARGS]
c_link_args = [$L_ARGS]
cpp_link_args = [$L_ARGS]
[host_machine]
system = 'linux'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'
EOF

    if [ ! -f "$W/build-zink/build.ninja" ]; then
        rm -rf "$W/build-zink"
        meson setup "$W/build-zink" "$SRC" \
            --cross-file "$W/zink-cross.ini" \
            --wrap-mode=nodownload \
            -Dbuildtype=release \
            -Db_ndebug=true \
            -Dplatforms= \
            -Dvulkan-drivers=freedreno \
            -Dfreedreno-kmds=kgsl \
            -Dgallium-drivers=zink \
            -Dopengl=false \
            -Dgles1=enabled \
            -Dgles2=enabled \
            -Degl=enabled \
            -Dglx=disabled \
            -Dgbm=disabled \
            -Dglvnd=disabled \
            -Dllvm=disabled \
            -Dshader-cache=enabled \
            -Dshader-cache-max-size=256M \
            -Dzstd=disabled \
            -Dzlib=disabled \
            -Dexpat=disabled \
            -Dxmlconfig=disabled \
            -Dlibunwind=disabled \
            -Dvalgrind=disabled \
            -Dbuild-tests=false \
            -Dvideo-codecs= \
            -Dtools= \
            -Dvulkan-icd-dir=x
    fi

    G="src/gallium/targets/dri/libgallium-27.0.0-devel.so"
    A="src/mesa/glapi"
    ninja -C "$W/build-zink" \
        src/egl/libEGL.so.1.0.0 \
        "$G" \
        "$A/es1api/libGLESv1_CM.so.1.1.0" \
        "$A/es2api/libGLESv2.so.2.0.0"

    for x in \
        "src/egl/libEGL.so.1.0.0:libEGL_impl" \
        "$A/es1api/libGLESv1_CM.so.1.1.0:libGLESv1_impl" \
        "$A/es2api/libGLESv2.so.2.0.0:libGLESv2_impl" \
        "$A/es2api/libGLESv2.so.2.0.0:libGLESv3_impl" \
        "$G:libgallium-27.0.0-devel"; do
        strip --strip-unneeded -o "$DEST/gles/${x#*:}.so" "$W/build-zink/${x%:*}"
    done
    ls -lh "$DEST/gles/"*.so
fi

# 3. Build lavapipe (libvulkan_lvp.so) with static LLVM, static libstdc++/libgcc,
#    and bundled non-libc deps patched to HarmonyOS DT_NEEDED libc.so so it
#    loads directly inside HarmonyOS musl userland.
if [ "$TARGET" = "all" ] || [ "$TARGET" = "lvp" ]; then
    echo "[mesa] building lavapipe (libvulkan_lvp.so)..."
    LVP_STAMP="lvp-static-v3"

    # HarmonyOS ld-musl-aarch64.so.1 omits pthread_setcanceltype (used by static libstdc++/LLVM).
    cat > "$W/lib/lvp_ohos_compat.c" <<'CEOF'
__attribute__((visibility("hidden")))
int pthread_setcanceltype(int type, int *oldtype) {
    if (oldtype) *oldtype = 0;
    (void)type;
    return 0;
}
CEOF
    clang -O2 -fPIC -mno-outline-atomics -c "$W/lib/lvp_ohos_compat.c" -o "$W/lib/lvp_ohos_compat.o"

    cat > "$W/lvp-native.ini" <<EOF
[binaries]
c = 'clang'
cpp = 'clang++'
ar = 'ar'
strip = 'strip'
[built-in options]
c_args = ['-mno-outline-atomics','-D_GNU_SOURCE','-DMSH_OHOS','-Wno-everything']
cpp_args = ['-mno-outline-atomics','-D_GNU_SOURCE','-DMSH_OHOS','-Wno-everything']
c_link_args = ['-fuse-ld=lld','$W/lib/lvp_ohos_compat.o','-static-libstdc++','-static-libgcc','-Wl,-z,max-page-size=16384','-Wl,-rpath,\$ORIGIN','-Wl,--build-id=sha1']
cpp_link_args = ['-fuse-ld=lld','$W/lib/lvp_ohos_compat.o','-static-libstdc++','-static-libgcc','-Wl,-z,max-page-size=16384','-Wl,-rpath,\$ORIGIN','-Wl,--build-id=sha1']
EOF

    if [ ! -f "$W/build-lvp/build.ninja" ] || [ ! -f "$W/build-lvp/.stamp" ] || [ "$(cat "$W/build-lvp/.stamp")" != "$LVP_STAMP" ]; then
        rm -rf "$W/build-lvp"
        meson setup "$W/build-lvp" "$SRC" \
            --native-file "$W/lvp-native.ini" \
            --wrap-mode=nodownload \
            -Dbuildtype=release \
            -Db_ndebug=true \
            -Dplatforms= \
            -Dvulkan-drivers=swrast \
            -Dgallium-drivers=llvmpipe \
            -Dopengl=false \
            -Dgles1=disabled \
            -Dgles2=disabled \
            -Degl=disabled \
            -Dglx=disabled \
            -Dgbm=disabled \
            -Dglvnd=disabled \
            -Dllvm=enabled \
            -Dshared-llvm=disabled \
            -Dspirv-tools=disabled \
            -Dshader-cache=enabled \
            -Dshader-cache-max-size=256M \
            -Dzstd=disabled \
            -Dzlib=disabled \
            -Dexpat=disabled \
            -Dxmlconfig=disabled \
            -Dlibunwind=disabled \
            -Dvalgrind=disabled \
            -Dbuild-tests=false \
            -Dvideo-codecs= \
            -Dtools= \
            -Dvulkan-icd-dir=x
        echo "$LVP_STAMP" > "$W/build-lvp/.stamp"
    fi

    ninja -C "$W/build-lvp" src/gallium/targets/lavapipe/libvulkan_lvp.so
    strip --strip-unneeded -o "$DEST/libvulkan_lvp.so" \
        "$W/build-lvp/src/gallium/targets/lavapipe/libvulkan_lvp.so"
    patchelf --replace-needed libc.musl-aarch64.so.1 libc.so "$DEST/libvulkan_lvp.so"

    # Bundle any remaining non-libc shared libraries required by libvulkan_lvp.so
    # (e.g. libdrm.so.2, libz.so.1, libzstd.so.1 from llvm-config --system-libs),
    # patched to HarmonyOS DT_NEEDED libc.so so $ORIGIN RPATH resolves them cleanly.
    for dep in $(readelf -d "$DEST/libvulkan_lvp.so" | awk -F'[][]' '/NEEDED/{print $2}'); do
        case "$dep" in
            libc.so) continue ;;
            *)
                if [ -f "/usr/lib/$dep" ]; then
                    cp -L "/usr/lib/$dep" "$DEST/$dep"
                    strip --strip-unneeded "$DEST/$dep"
                    patchelf --replace-needed libc.musl-aarch64.so.1 libc.so "$DEST/$dep"
                fi
                ;;
        esac
    done
    # Verify zero unresolved symbols against sysroot libc.so + bundled deps
    python3 - "$S/lib/libc.so" "$DEST" <<'PY'
import glob, subprocess, sys
def defs(p):
    out = subprocess.check_output(["nm", "-D", "--defined-only", p]).decode()
    return {l.split()[2].split("@")[0] for l in out.splitlines() if len(l.split()) >= 3}
have = defs(sys.argv[1])
for dep in glob.glob(sys.argv[2] + "/lib*.so*"):
    if not dep.endswith("libvulkan_lvp.so"):
        have |= defs(dep)
undef = {l.split()[1].split("@")[0] for l in subprocess.check_output(["nm", "-D", "--undefined-only", sys.argv[2] + "/libvulkan_lvp.so"]).decode().splitlines() if len(l.split()) >= 2 and l.split()[0] == "U"}
missing = sorted(undef - have)
if missing:
    print(f"[mesa] ERROR: unresolved symbols in libvulkan_lvp.so against sysroot libc.so: {missing}", file=sys.stderr)
    sys.exit(1)
print("[mesa] symbol check PASS: 0 unresolved symbols in libvulkan_lvp.so")
PY
    ls -lh "$DEST"/lib*.so*
fi

# 4. Build Mesa Venus (libvulkan_virtio.so, virtio-gpu Vulkan 1.4 ICD) with
#    pinned venus-protocol subproject and bundled libdrm.so.2 patched to libc.so.
if [ "$TARGET" = "all" ] || [ "$TARGET" = "virtio" ]; then
    echo "[mesa] building Venus (libvulkan_virtio.so)..."
    VIRTIO_STAMP="virtio-v1-${VENUS_PROTOCOL_TAG}"
    VP_DIR="$SRC/subprojects/venus-protocol-${VENUS_PROTOCOL_TAG#v}"
    if [ ! -f "$VP_DIR/meson.build" ]; then
        echo "[mesa] fetching venus-protocol $VENUS_PROTOCOL_TAG..."
        rm -rf "$VP_DIR"
        if [ -n "${VENUS_PROTOCOL_LOCAL_GIT:-}" ] && [ -d "${VENUS_PROTOCOL_LOCAL_GIT}" ]; then
            mkdir -p "$VP_DIR"
            git -C "$VENUS_PROTOCOL_LOCAL_GIT" archive "$VENUS_PROTOCOL_TAG" | tar -xf - -C "$VP_DIR"
        else
            git clone --depth 1 --branch "$VENUS_PROTOCOL_TAG" "$VENUS_PROTOCOL_URL" "$VP_DIR"
            rm -rf "$VP_DIR/.git"
        fi
    fi

    cat > "$W/lib/vn_ohos_compat.c" <<'CEOF'
__attribute__((visibility("hidden")))
int pthread_setcanceltype(int type, int *oldtype) {
    if (oldtype) *oldtype = 0;
    (void)type;
    return 0;
}
CEOF
    clang -O2 -fPIC -mno-outline-atomics -c "$W/lib/vn_ohos_compat.c" -o "$W/lib/vn_ohos_compat.o"

    cat > "$W/virtio-native.ini" <<EOF
[binaries]
c = 'clang'
cpp = 'clang++'
ar = 'ar'
strip = 'strip'
[built-in options]
c_args = ['-mno-outline-atomics','-D_GNU_SOURCE','-DMSH_OHOS','-Wno-everything']
cpp_args = ['-mno-outline-atomics','-D_GNU_SOURCE','-DMSH_OHOS','-Wno-everything']
c_link_args = ['-fuse-ld=lld','$W/lib/vn_ohos_compat.o','-static-libstdc++','-static-libgcc','-Wl,-z,max-page-size=16384','-Wl,-rpath,\$ORIGIN','-Wl,--build-id=sha1']
cpp_link_args = ['-fuse-ld=lld','$W/lib/vn_ohos_compat.o','-static-libstdc++','-static-libgcc','-Wl,-z,max-page-size=16384','-Wl,-rpath,\$ORIGIN','-Wl,--build-id=sha1']
EOF

    if [ ! -f "$W/build-virtio/build.ninja" ] || [ ! -f "$W/build-virtio/.stamp" ] || [ "$(cat "$W/build-virtio/.stamp")" != "$VIRTIO_STAMP" ]; then
        rm -rf "$W/build-virtio"
        meson setup "$W/build-virtio" "$SRC" \
            --native-file "$W/virtio-native.ini" \
            --wrap-mode=nodownload \
            -Dbuildtype=release \
            -Db_ndebug=true \
            -Dplatforms= \
            -Dvulkan-drivers=virtio \
            -Dgallium-drivers= \
            -Dopengl=false \
            -Dgles1=disabled \
            -Dgles2=disabled \
            -Degl=disabled \
            -Dglx=disabled \
            -Dgbm=disabled \
            -Dglvnd=disabled \
            -Dllvm=disabled \
            -Dspirv-tools=disabled \
            -Dshader-cache=enabled \
            -Dshader-cache-max-size=256M \
            -Dzstd=disabled \
            -Dzlib=disabled \
            -Dexpat=disabled \
            -Dxmlconfig=disabled \
            -Dlibunwind=disabled \
            -Dvalgrind=disabled \
            -Dbuild-tests=false \
            -Dvideo-codecs= \
            -Dtools= \
            -Dvulkan-icd-dir=x
        echo "$VIRTIO_STAMP" > "$W/build-virtio/.stamp"
    fi

    ninja -C "$W/build-virtio" src/virtio/vulkan/libvulkan_virtio.so
    strip --strip-unneeded -o "$DEST/libvulkan_virtio.so" \
        "$W/build-virtio/src/virtio/vulkan/libvulkan_virtio.so"
    patchelf --replace-needed libc.musl-aarch64.so.1 libc.so "$DEST/libvulkan_virtio.so"

    for dep in $(readelf -d "$DEST/libvulkan_virtio.so" | awk -F'[][]' '/NEEDED/{print $2}'); do
        case "$dep" in
            libc.so) continue ;;
            *)
                if [ -f "/usr/lib/$dep" ]; then
                    cp -L "/usr/lib/$dep" "$DEST/$dep"
                    strip --strip-unneeded "$DEST/$dep"
                    patchelf --replace-needed libc.musl-aarch64.so.1 libc.so "$DEST/$dep"
                fi
                ;;
        esac
    done

    python3 - "$S/lib/libc.so" "$DEST" <<'PY'
import glob, subprocess, sys
def defs(p):
    out = subprocess.check_output(["nm", "-D", "--defined-only", p]).decode()
    return {l.split()[2].split("@")[0] for l in out.splitlines() if len(l.split()) >= 3}
def undefs(p):
    out = subprocess.check_output(["nm", "-D", "--undefined-only", p]).decode()
    return {l.split()[1].split("@")[0] for l in out.splitlines() if len(l.split()) >= 2 and l.split()[0] == "U"}
libc_syms = defs(sys.argv[1])
deps = [p for p in glob.glob(sys.argv[2] + "/lib*.so*") if not p.endswith(("libvulkan_lvp.so", "libvulkan_virtio.so"))]
have = set(libc_syms)
for dep in deps:
    have |= defs(dep)
    dep_missing = sorted(undefs(dep) - libc_syms)
    if dep_missing:
        print(f"[mesa] ERROR: unresolved symbols in {dep} against sysroot libc.so: {dep_missing}", file=sys.stderr)
        sys.exit(1)
missing = sorted(undefs(sys.argv[2] + "/libvulkan_virtio.so") - have)
if missing:
    print(f"[mesa] ERROR: unresolved symbols in libvulkan_virtio.so against sysroot libc.so: {missing}", file=sys.stderr)
    sys.exit(1)
print("[mesa] symbol check PASS: 0 unresolved symbols in libvulkan_virtio.so and bundled deps")
PY
    ls -lh "$DEST"/libvulkan_virtio.so "$DEST"/libdrm.so.* 2>/dev/null || ls -lh "$DEST"/lib*.so*
fi
