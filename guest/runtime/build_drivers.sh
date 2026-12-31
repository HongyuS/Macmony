#!/bin/sh
# Build all HarmonyOS guest VDI drivers, Vulkan front-end (vulkan.msh.so),
# display composer/gralloc (with AF_VSOCK transport), helpers, and musl unit
# tests into $OUT/drivers without modifying the source repository.
# Runs inside the builder container.
set -eu

REPO="${1:?usage: build_drivers.sh <repo_dir> <out_dir>}"
OUT="${2:?usage: build_drivers.sh <repo_dir> <out_dir>}"

S="$OUT/sysroot"
[ -d "$S/include" ] || { echo "[drivers] missing sysroot at $S" >&2; exit 1; }

O="$OUT/drivers/vendor/lib64"
SYS="$OUT/drivers/system/lib64"
B="$OUT/drivers/bin"
T="$OUT/obj/drivers"
mkdir -p "$O/passthrough/indirect" "$O/hw" "$SYS" "$B" "$T"

H="-target aarch64-linux-musl -nostdinc -isystem $S/cl -isystem $S/include"
X="-target aarch64-linux-musl -nostdinc -nostdinc++ -isystem $S/cl -isystem $S/include"
F="clang++ $X -I$S/vulkan -I$REPO/drivers -I$REPO/protocol -march=armv8.2-a -mno-outline-atomics -O2 -fPIC -fno-exceptions -fno-rtti -fno-stack-protector -fno-threadsafe-statics -fvisibility=hidden -std=c++20 -Wall -Wno-unused -Wno-missing-field-initializers -Wno-parentheses"
L="ld.lld -shared -Bsymbolic --eh-frame-hdr -z max-page-size=16384"

# Generate minimal link stubs matching HarmonyOS system library sonames
names() {
    lib="$1"; shift
    {
        printf '.text\n'
        for sym in "$@"; do
            printf '.globl %s\n.type %s,%%function\n%s: ret\n' "$sym" "$sym" "$sym"
        done
    } > "$T/$lib.s"
    clang -target aarch64-linux-musl -c "$T/$lib.s" -o "$T/$lib.o"
    $L -soname "$lib" "$T/$lib.o" -o "$T/$lib"
}

names libhilog.so HiLogPrint
names libc++.so _Znwm _ZdlPv
names libwpa_hdi_client.z.so WpaEventReport
names libhdf_host.z.so HdfDeviceObjectAlloc HdfDeviceObjectCheckInterfaceDesc HdfDeviceObjectPublishService HdfDeviceObjectRegister HdfDeviceObjectSetInterfaceDesc HdfDeviceSetClass
names libhdf_ipc_adapter.z.so HdfRemoteServiceCheckInterfaceToken HdfRemoteServiceObtain HdfRemoteServiceRecycle HdfRemoteServiceSetInterfaceDesc HdfRemoteServiceWriteInterfaceToken SbufToParcel
names libhdf_utils.z.so HdfSbufReadInt32 HdfSbufReadRemoteService HdfSbufReadString HdfSbufReadUint32 HdfSbufReadUint64 HdfSbufReadUnpadBuffer HdfSbufRecycle HdfSbufTypedObtain HdfSbufWriteInt32 HdfSbufWriteRemoteService HdfSbufWriteString HdfSbufWriteUint32 HdfSbufWriteUint64 HdfSbufWriteUnpadBuffer
names libhdi.z.so HDIDeviceManagerGet DevmgrLoadDevice
names libutils.z.so _ZN4OHOS7RefBaseC2Ev _ZN4OHOS7RefBase12IncStrongRefEPKv

driver() {
    src="$1"
    dst="$2"
    base="${src##*/}"
    $F -DSYSTEM_NEW -fno-sized-deallocation -c "$REPO/drivers/$src.cc" -o "$T/$base.o"
    $L -soname "${dst##*/}" --no-undefined "$T/$base.o" "$T/libhilog.so" "$T/libc++.so" "$S/lib/libc.so" -o "$O/$dst"
}

driver display/gralloc passthrough/indirect/libdisplay_buffer_vdi_impl.z.so
driver display/composer libdisplay_composer_vdi_impl.z.so
driver audio/audio libaudio_primary_impl.z.so
driver video/omx passthrough/indirect/libOMX_Core.z.so
driver video/gralloc_priv passthrough/libgralloc_priv.z.so

$F -DSYSTEM_NEW -fno-sized-deallocation -c "$REPO/drivers/display/luminance.cc" -o "$T/luminance.o"
$L -soname libluminance_ext.z.so --no-undefined "$T/luminance.o" "$T/libhilog.so" "$T/libc++.so" "$S/lib/libc.so" -o "$SYS/libluminance_ext.z.so"

# Keep the descriptor set in the SPIR-V and the pipeline layout in agreement.
for f in shrink.comp across.comp down.frag; do
    for set in 3 5; do
        glslangValidator -DHPS_SET=$set -V --target-env vulkan1.1 -Os "$REPO/drivers/vulkan/blur/$f" --vn "sh_${f%.*}_$set" -o "$T/$f.$set.h" > /dev/null
    done
done
glslangValidator -V --target-env vulkan1.1 -Os "$REPO/drivers/vulkan/blur/all.vert" --vn sh_all -o "$T/all.vert.h" > /dev/null
$F -I"$T" -c "$REPO/drivers/vulkan/icd.cc" -o "$T/icd.o"
$L -soname vulkan.msh.so --no-undefined "$T/icd.o" "$T/libhilog.so" "$S/lib/libc.so" -o "$O/passthrough/vulkan.msh.so"

for x in hal:libwifi_hal_hw wpa:libwpa; do
    s="${x%%:*}"
    d="${x#*:}.z.so"
    $F -c "$REPO/drivers/wifi/$s.cc" -o "$T/wifi_$s.o"
    $L -soname "$d" --no-undefined "$T/wifi_$s.o" "$T/libhilog.so" "$T/libc++.so" "$T/libwpa_hdi_client.z.so" "$S/lib/libc.so" -o "$O/$d"
done

$F -c "$REPO/drivers/sim/ril.cc" -o "$T/ril.o"
$L -soname libmsh_ril.z.so --no-undefined "$T/ril.o" "$T/libhilog.so" "$S/lib/libc.so" -o "$O/libmsh_ril.z.so"

$F -c "$REPO/drivers/camera/camera.cc" -o "$T/camera.o"
$L -soname libdistributed_camera_host_config.z.so --no-undefined "$T/camera.o" \
    "$T/libhdf_host.z.so" "$T/libhdf_ipc_adapter.z.so" "$T/libhdf_utils.z.so" \
    "$T/libhilog.so" "$S/lib/libc.so" -o "$O/libdistributed_camera_host_config.z.so"

$F -c "$REPO/drivers/gnss/vendor_gnss.cc" -o "$T/vendor_gnss.o"
$L -soname vendorGnssAdapter.so --no-undefined "$T/vendor_gnss.o" \
    "$T/libhilog.so" "$S/lib/libc.so" -o "$O/hw/vendorGnssAdapter.so"

printf '.text\n.globl _start\n_start: mov x29,#0\nmov x30,#0\nldr x1,[sp]\nadd x2,sp,#8\nadrp x0,main\nadd x0,x0,:lo12:main\nmov x3,#0\nmov x4,#0\nmov x5,#0\nbl __libc_start_main\n' > "$T/start.s"
clang -target aarch64-linux-musl -c "$T/start.s" -o "$T/start.o"

program() {
    src="$1"
    dst="$2"
    extra="${3:-}"
    clang $H -O1 -fPIC -Wall -Wno-empty-body -c "$REPO/drivers/helpers/$src.c" -o "$T/$src.o"
    ld.lld -pie -dynamic-linker /lib/ld-musl-aarch64.so.1 "$T/start.o" "$T/$src.o" $extra "$S/lib/libc.so" -o "$B/$dst"
}

program hdfload hdfload "$T/libhdi.z.so"
program zone msh_zone
program follow msh_follow "$T/libhilog.so"

clang $H -O1 -fPIC -fvisibility=hidden -Wall -c "$REPO/chip/teec.c" -o "$T/teec.o"
ld.lld -shared -z max-page-size=16384 -soname libteec.so --no-undefined "$T/teec.o" "$S/lib/libc.so" -o "$B/libteec.so"

$F -c "$REPO/drivers/recovery/shim.cc" -o "$T/recovery.o"
ld.lld -shared -z max-page-size=16384 -soname libmsh_recovery.so --no-undefined "$T/recovery.o" "$T/libutils.z.so" "$T/libc++.so" "$S/lib/libc.so" -o "$B/libmsh_recovery.so"

# Compile standalone guest Vulkan/Venus smoke test (depends only on musl libc.so)
mkdir -p "$OUT/tests" "$T/smoke_shaders"
glslangValidator -V --target-env vulkan1.1 -Os "$REPO/guest/runtime/tests/shaders/smoke_comp.comp" --vn sh_smoke_comp -o "$T/smoke_shaders/smoke_comp.h" > /dev/null
glslangValidator -V --target-env vulkan1.1 -Os "$REPO/guest/runtime/tests/shaders/smoke_tri.vert" --vn sh_smoke_tri_vert -o "$T/smoke_shaders/smoke_tri_vert.h" > /dev/null
glslangValidator -V --target-env vulkan1.1 -Os "$REPO/guest/runtime/tests/shaders/smoke_tri.frag" --vn sh_smoke_tri_frag -o "$T/smoke_shaders/smoke_tri_frag.h" > /dev/null
glslangValidator -V --target-env vulkan1.1 -Os "$REPO/guest/runtime/tests/shaders/smoke_ddgr.frag" --vn sh_smoke_ddgr_frag -o "$T/smoke_shaders/smoke_ddgr_frag.h" > /dev/null
$F -I"$T/smoke_shaders" -c "$REPO/guest/runtime/tests/venus_smoke.cc" -o "$T/venus_smoke.o"
ld.lld -pie -dynamic-linker /lib/ld-musl-aarch64.so.1 -z max-page-size=16384 \
    --export-dynamic-symbol=HiLogPrint -rpath '$ORIGIN:/vendor/lib64/passthrough' \
    "$T/start.o" "$T/venus_smoke.o" "$S/lib/libc.so" -o "$B/venus_smoke"
cp -f "$B/venus_smoke" "$OUT/tests/venus_smoke"

# Compile standalone guest Mesa Zink + EGL/GLES 3.0 smoke test (musl libc.so only)
$F -c "$REPO/guest/runtime/tests/zink_egl_smoke.cc" -o "$T/zink_egl_smoke.o"
ld.lld -pie -dynamic-linker /lib/ld-musl-aarch64.so.1 -z max-page-size=16384 \
    --export-dynamic-symbol=HiLogPrint -rpath '$ORIGIN:/vendor/lib64/passthrough:/system/lib64' \
    "$T/start.o" "$T/zink_egl_smoke.o" "$S/lib/libc.so" -o "$B/zink_egl_smoke"
cp -f "$B/zink_egl_smoke" "$OUT/tests/zink_egl_smoke"

# Build standalone pre-init libvulkan.so shim for zink_egl_smoke --direct-vk
mkdir -p "$O/passthrough/smoke"
clang $H -O2 -fPIC -fvisibility=hidden -Wall -Wextra -Werror \
    -c "$REPO/guest/runtime/tests/vk_smoke_shim.c" -o "$T/vk_smoke_shim.o"
$L -soname libvulkan.so --no-undefined "$T/vk_smoke_shim.o" "$S/lib/libc.so" \
    -o "$O/passthrough/smoke/libvulkan.so"

# Compile guest root AF_VSOCK input bridge daemon (runs outside msh from initramfs)
clang -target aarch64-linux-musl -O2 -Wall -Wextra -Werror -static \
    -I"$REPO/drivers/display" \
    "$REPO/guest/runtime/macmony_inputd.c" -o "$B/macmony_inputd"
cp -f "$B/macmony_inputd" "$OUT/tests/macmony_inputd"

# Compile HarmonyOS guest clipboard & IME commit daemon (runs inside msh)
clang $H -O2 -fPIC -Wall -Wextra -Werror -I"$REPO/drivers/display" \
    -c "$REPO/guest/runtime/macmony_clipd.c" -o "$T/macmony_clipd.o"
ld.lld -pie -dynamic-linker /lib/ld-musl-aarch64.so.1 -z max-page-size=16384 \
    -rpath '/system/lib64:/system/lib64/ndk:/system/lib64/platformsdk' \
    "$T/start.o" "$T/macmony_clipd.o" "$S/lib/libc.so" -o "$B/macmony_clipd"
cp -f "$B/macmony_clipd" "$OUT/tests/macmony_clipd"

# Compile HarmonyOS guest absolute PC pointer daemon (runs inside msh)
clang $H -O2 -fPIC -Wall -Wextra -Werror -I"$REPO/drivers/display" \
    -c "$REPO/guest/runtime/macmony_pointerd.c" -o "$T/macmony_pointerd.o"
ld.lld -pie -dynamic-linker /lib/ld-musl-aarch64.so.1 -z max-page-size=16384 \
    -rpath '/system/lib64:/system/lib64/ndk:/system/lib64/platformsdk' \
    "$T/start.o" "$T/macmony_pointerd.o" "$S/lib/libc.so" -o "$B/macmony_pointerd"
cp -f "$B/macmony_pointerd" "$OUT/tests/macmony_pointerd"

# Compile HarmonyOS guest ecosystem sync daemon (AF_VSOCK port 5005, runs inside msh)
clang $H -O2 -fPIC -Wall -Wextra -Werror -I"$REPO/guest/runtime" \
    -c "$REPO/guest/runtime/macmony_sysd.c" -o "$T/macmony_sysd.o"
ld.lld -pie -dynamic-linker /lib/ld-musl-aarch64.so.1 -z max-page-size=16384 \
    -rpath '/system/lib64:/system/lib64/ndk:/system/lib64/platformsdk' \
    "$T/start.o" "$T/macmony_sysd.o" "$S/lib/libc.so" -o "$B/macmony_sysd"
cp -f "$B/macmony_sysd" "$OUT/tests/macmony_sysd"

# Compile standalone guest ALSA + audio VDI smoke test (runs inside msh)
$F -c "$REPO/guest/runtime/tests/audio_alsa_smoke.cc" -o "$T/audio_alsa_smoke.o"
ld.lld -pie -dynamic-linker /lib/ld-musl-aarch64.so.1 -z max-page-size=16384 \
    --export-dynamic-symbol=HiLogPrint -rpath '$ORIGIN:/vendor/lib64' \
    "$T/start.o" "$T/audio_alsa_smoke.o" "$S/lib/libc.so" -o "$B/audio_alsa_smoke"
cp -f "$B/audio_alsa_smoke" "$OUT/tests/audio_alsa_smoke"

# Compile standalone guest networking smoke test (runs inside msh)
clang $H -O2 -fPIC -Wall -Wextra -Werror \
    -c "$REPO/guest/runtime/tests/net_smoke.c" -o "$T/net_smoke.o"
ld.lld -pie -dynamic-linker /lib/ld-musl-aarch64.so.1 -z max-page-size=16384 \
    "$T/start.o" "$T/net_smoke.o" "$S/lib/libc.so" -o "$B/net_smoke"
cp -f "$B/net_smoke" "$OUT/tests/net_smoke"

# Compile guest sideload daemon when present (runs outside msh from initramfs)
if [ -f "$REPO/guest/sideload/macmony_sideloadd.c" ]; then
    clang -target aarch64-linux-musl -O2 -Wall -Wextra -Werror -static \
        -I"$REPO/guest/sideload" \
        "$REPO/guest/sideload/macmony_sideloadd.c" -o "$B/macmony_sideloadd"
    cp -f "$B/macmony_sideloadd" "$OUT/tests/macmony_sideloadd"
fi

# Compile and execute guest musl ARM64 unit tests
clang++ -std=c++20 -O2 -Wall -Wextra -Werror -I"$REPO/drivers/vulkan" \
    "$REPO/guest/runtime/tests/test_spirv_sanitize.cc" -o "$OUT/tests/test_spirv_sanitize_musl"
"$OUT/tests/test_spirv_sanitize_musl"

clang++ -std=c++20 -O2 -Wall -Wextra -Werror -I"$REPO/drivers/display" \
    "$REPO/guest/runtime/tests/test_vsock_disp.cc" -o "$OUT/tests/test_vsock_disp_musl"
"$OUT/tests/test_vsock_disp_musl"

clang -O2 -Wall -Wextra -Werror -I"$REPO/guest/runtime" \
    "$REPO/guest/runtime/macmony_sysd.c" -lm -o "$OUT/tests/test_macmony_sysd_musl"
"$OUT/tests/test_macmony_sysd_musl" --unit-test

clang++ -std=c++20 -O2 -Wall -Wextra -Werror -pthread \
    "$REPO/guest/runtime/tests/test_vendor_gnss.cc" -o "$OUT/tests/test_vendor_gnss_musl"
"$OUT/tests/test_vendor_gnss_musl"

clang++ -std=c++20 -O2 -Wall -Wextra -Werror -I"$REPO/drivers/camera" \
    "$REPO/guest/runtime/tests/test_vsock_cam.cc" -o "$OUT/tests/test_vsock_cam_musl"
"$OUT/tests/test_vsock_cam_musl"

clang -O2 -Wall -Wextra -Werror -DMACMONY_INPUTD_UNIT_TEST -I"$REPO/drivers/display" \
    "$REPO/guest/runtime/macmony_inputd.c" -o "$OUT/tests/test_macmony_inputd_musl"
"$OUT/tests/test_macmony_inputd_musl"

COUNT=$(find "$O" "$B" -type f | wc -l)
echo "[drivers] built $COUNT artifacts into $OUT/drivers"
