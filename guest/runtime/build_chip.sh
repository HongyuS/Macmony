#!/bin/bash
# Build the software security chip libraries (HUKS, user_auth, pin_auth) from
# public OpenHarmony sources into $OUT/chip/out without writing inside the
# source repository. Runs inside the builder container.
set -euo pipefail

REPO="${1:?usage: build_chip.sh <repo_dir> <out_dir>}"
OUT="${2:?usage: build_chip.sh <repo_dir> <out_dir>}"

CHIP_WORK="$OUT/chip"
SRC="$CHIP_WORK/src"
GEN="$CHIP_WORK/gen"
STUBS="$CHIP_WORK/stubs"
DEST="$CHIP_WORK/out"
LIBCXX_INC="$CHIP_WORK/libcxx-inc"
OBJ="$OUT/obj/chip"
mkdir -p "$SRC" "$GEN" "$STUBS" "$DEST" "$LIBCXX_INC" "$OBJ"

cp "$REPO/chip/inc/__config_site" "$LIBCXX_INC/"

# 1. Generate link stubs from chip/names.txt (no firmware binary required)
echo "[chip] generating HarmonyOS symbol stubs..."
for l in $(grep -v '^#' "$REPO/chip/names.txt" | cut -d' ' -f1 | sort -u); do
    awk -v l="$l" 'BEGIN { print ".text" }
        $1 == l && $2 == "f" { printf ".globl %s\n.type %s,%%function\n%s: ret\n", $3, $3, $3 }
        $1 == l && $2 == "o" { printf ".data\n.globl %s\n.type %s,%%object\n.size %s,64\n%s: .zero 64\n.text\n", $3, $3, $3, $3 }' \
        "$REPO/chip/names.txt" > "$OBJ/$l.s"
    soname="$l"
    [ "$l" != ld-musl-aarch64.so.1 ] || soname=libc.so
    clang -target aarch64-linux-musl -c "$OBJ/$l.s" -o "$OBJ/$l.o"
    ld.lld -shared -soname "$soname" "$OBJ/$l.o" -o "$STUBS/$l"
done

# 2. Fetch public OpenHarmony sources + libcxx 15.0.7 into $SRC (cached across runs)
P="$REPO/chip/msh.patch"
P2="$REPO/chip/sources.txt"
NEW=""
PIDS=""
cd "$SRC"
for r in security_huks drivers_peripheral drivers_interface drivers_hdf_core commonlibrary_c_utils hiviewdfx_hilog third_party_bounds_checking_function useriam_user_auth_framework; do
    if [ ! -d "$r" ]; then
        NEW="$NEW $r"
        rev="$(awk -v r="$r" '$1 == r { print $2 }' "$P2")"
        (
            curl -fsSL "https://codeload.github.com/openharmony/$r/tar.gz/$rev" | tar xz
            mv "$r"-* "$r"
        ) &
        PIDS="$PIDS $!"
    fi
done
if [ ! -d libcxx ]; then
    (
        curl -fsSL "https://github.com/llvm/llvm-project/releases/download/llvmorg-15.0.7/libcxx-15.0.7.src.tar.xz" | tar xJ
        mv libcxx-15.0.7.src libcxx
    ) &
    PIDS="$PIDS $!"
fi
for p in $PIDS; do wait "$p"; done

if [ -n "$NEW" ]; then
    grep '^+++ b/' "$P" | cut -c7- | while read -r f; do
        case " $NEW " in
            *" ${f%%/*} "*)
                sed -i 's/\r$//' "$f"
                ;;
        esac
    done
    for r in $NEW; do
        case "$r" in
            security_huks|drivers_peripheral)
                awk -v r="$r/" '/^--- a\//{on=index($0,"--- a/" r)==1} on' "$P" | patch -p1
                ;;
        esac
    done
fi
echo "[chip] sources ready:${NEW:- (cached)}"

# 3. Build hdi-gen and generate C++ HDI headers
G="drivers_hdf_core/framework/tools/hdi-gen"
HG="$OBJ/hg"
mkdir -p "$HG"
if [ ! -x "$OBJ/hdi-gen" ]; then
    echo "[chip] building hdi-gen..."
    export HG G
    for f in third_party_bounds_checking_function/src/*.c; do echo "$f"; done | \
        xargs -P "$(nproc)" -I{} sh -c 'gcc -O1 -fsigned-char -w -Ithird_party_bounds_checking_function/include -c "$1" -o "$HG/$(basename "$1").o"' _ {}
    find "$G" -name '*.cpp' -not -path '*/test/*' | \
        xargs -P "$(nproc)" -I{} sh -c 'g++ -O1 -fsigned-char -std=c++17 -w -include cstdint -include cstring -I"$G" -Ithird_party_bounds_checking_function/include -c "$1" -o "$HG/$(echo "$1" | tr / _).o"' _ {}
    g++ "$HG"/*.o -o "$OBJ/hdi-gen"
fi

cd "$SRC/drivers_interface"
for p in user_auth/v4_1 user_auth/v4_0 pin_auth/v3_0; do
    for i in "$p"/*.idl; do
        "$OBJ/hdi-gen" -c "$i" -d "$GEN" -r ohos.hdi:. -m passthrough -l cpp || \
            "$OBJ/hdi-gen" -c "$i" -d "$GEN" -r ohos.hdi:./
    done
done
echo "[chip] generated $(find "$GEN" -name '*.h' | wc -l) HDI headers"

# 4. Build libhuks_ca_hdi.z.so
echo "[chip] building libhuks_ca_hdi.z.so..."
H="$SRC/security_huks"
F="$H/frameworks/huks_standard/main"
E="$H/services/huks_standard/huks_engine/main"
OH="$OBJ/huks"
rm -rf "$OH" && mkdir -p "$OH"

CF="--target=aarch64-linux-ohos -march=armv8-a -mno-outline-atomics -O2 -fPIC -fno-stack-protector -fno-emulated-tls -ffunction-sections -fdata-sections -w -isystem /usr/include -DOPENSSL_SUPPRESS_DEPRECATED -DHKS_KEY_VERSION=3 -DL2_STANDARD -D_HARDWARE_ROOT_KEY_ -D_HUKS_LOG_ENABLE_ -DHKS_ENABLE_UPGRADE_KEY -DHKS_CHANGE_DERIVE_KEY_ALG_TO_HKDF -DHKS_SUPPORT_USER_AUTH_ACCESS_CONTROL -DHKS_CORE_ENABLE_HDI_DRIVER -DHKS_CONFIG_KEY_STORE_PATH=\"/data/service/el1/public/huks_service\""
INC="-I$REPO/chip/inc -I$SRC/third_party_bounds_checking_function/include -I$SRC/hiviewdfx_hilog/interfaces/native/innerkits/include"
for d in $(find "$H/interfaces/inner_api" "$F" "$E" "$H/utils" "$H/services/huks_standard/huks_service/main/core" "$H/services/huks_standard/huks_service/main/hks_storage" -name '*.h' -not -path '*mbedtls*' -not -path '*test*' -not -path '*lite*' | xargs -n1 dirname | sort -u); do
    INC="$INC -I$d"
done
SRCS="$(ls "$E"/core/src/*.c | grep -v lite) $(ls "$E"/device_cert_manager/src/*.c) $(ls "$F"/crypto_engine/openssl/src/*.c) $F/crypto_engine/crypto_common/src/hks_core_ability.c $REPO/chip/root_key.c $REPO/chip/useriam_types.c"
for f in ability base_check check_paramset common_check crypto_adapter error_msg param tags_type_manager errcode_adapter; do
    SRCS="$SRCS $F/common/src/hks_$f.c"
done
SRCS="$SRCS $(find "$F/os_dependency/posix" "$F/os_dependency/sysinfo" "$H/utils/list" "$H/utils/mutex" "$H/utils/crypto_adapter" -name '*.c' | grep -v 'test\|_lite')"

export CF INC OH
echo "$SRCS" | tr ' ' '\n' | xargs -P "$(nproc)" -I{} sh -c '
    b=$(basename "{}" .c)
    clang $CF $INC -c "{}" -o "$OH/$b.o" 2>"$OH/$b.err" || { echo "FAIL {}"; grep -m3 error "$OH/$b.err"; exit 1; }
'
printf '1.0 { global: HuksHdi*; DistributeKeyHdi*; local: *; };\n' > "$OH/ver"
ld.lld -shared -soname libhuks_ca_hdi.z.so --version-script "$OH/ver" --gc-sections --eh-frame-hdr \
    --no-undefined --allow-shlib-undefined -z max-page-size=4096 \
    "$OH"/*.o "$STUBS/libcrypto_openssl.z.so" "$STUBS/libsec_shared.z.so" \
    "$STUBS/libhilog.so" "$STUBS/ld-musl-aarch64.so.1" -o "$DEST/libhuks_ca_hdi.z.so"

# 5. Build user_auth and pin_auth
build_auth() {
    svc="$1"
    echo "[chip] building $svc..."
    PDIR="$SRC/drivers_peripheral/$svc/hdi_service"
    OA="$OBJ/$svc"
    rm -rf "$OA" && mkdir -p "$OA"
    ACF="--target=aarch64-linux-ohos -march=armv8-a -mno-outline-atomics -O2 -fPIC -fno-stack-protector -ffunction-sections -fdata-sections -w -Wno-c++11-narrowing -include $REPO/chip/inc/hdf_types.h -DOPENSSL_SUPPRESS_DEPRECATED"
    AINC="-I$REPO/chip/inc -I$SRC/third_party_bounds_checking_function/include -I$SRC/hiviewdfx_hilog/interfaces/native/innerkits/include -I$SRC/commonlibrary_c_utils/base/include -I$SRC/drivers_hdf_core/interfaces/inner_api/hdi -I$SRC/drivers_hdf_core/interfaces/inner_api/utils -I$SRC/drivers_hdf_core/interfaces/inner_api/osal/shared -I$GEN -I$GEN/$svc"
    for d in $(find "$PDIR" "$SRC/drivers_peripheral/$svc/common" -name '*.h' | xargs -n1 dirname | sort -u); do
        AINC="$AINC -I$d"
    done
    CXX="-nostdinc++ -isystem $LIBCXX_INC -isystem $SRC/libcxx/include -std=c++17 -D_LIBCPP_HAS_NO_VENDOR_AVAILABILITY_ANNOTATIONS -D_LIBCPP_DISABLE_AVAILABILITY"
    ASRCS="$(find "$PDIR" \( -name '*.c' -o -name '*.cpp' \) | grep -v 'driver.cpp\|token_key.c')"
    for extra in "$REPO/chip/${svc}_"*.c "$REPO/chip/${svc}_"*.cpp; do
        if [ -f "$extra" ]; then
            ASRCS="$ASRCS $extra"
        fi
    done
    export ACF AINC OA CXX
    echo "$ASRCS" | tr ' ' '\n' | xargs -P "$(nproc)" -I{} sh -c '
        b=$(basename "{}" | tr . _)
        case "{}" in
            *.cpp) clang++ $ACF $CXX -isystem /usr/include $AINC -c "{}" -o "$OA/$b.o" 2>"$OA/$b.err" ;;
            *)     clang $ACF -isystem /usr/include $AINC -c "{}" -o "$OA/$b.o" 2>"$OA/$b.err" ;;
        esac || { echo "FAIL {}"; grep -m3 error "$OA/$b.err"; exit 1; }
    '
    printf 'static const char n[]="N4OHOS7RefBaseE"; extern void*_ZTVN10__cxxabiv117__class_type_infoE[]; __attribute__((visibility("hidden"))) const void*_ZTIN4OHOS7RefBaseE[2]={(void*)(_ZTVN10__cxxabiv117__class_type_infoE+2),n};\n' > "$OA/ti.c"
    clang $ACF -c "$OA/ti.c" -o "$OA/ti.o"
    case "$svc" in
        user_auth) N=libuser_auth_interface_service_4.1.z.so; G=UserAuthInterfaceImplGetInstance ;;
        pin_auth)  N=libpin_auth_interface_service_3.0.z.so;  G=PinAuthInterfaceImplGetInstance ;;
    esac
    # Link the same user_auth engine both as the user_auth_host driver and, for
    # HarmonyOS 7.0.0.130+, as the libuser_auth_tee.z.so TEE bridge.
    link_auth() {
        local out_name="$1" export_sym="$2" excl_pat="$3"
        echo "{ global: $export_sym; local: *; };" > "$OA/ver"
        local objs=()
        for o in "$OA"/*.o; do
            if [ -n "$excl_pat" ] && [[ "$(basename "$o")" == *"$excl_pat"* ]]; then
                continue
            fi
            objs+=("$o")
        done
        ld.lld -shared -soname "$out_name" --version-script "$OA/ver" --gc-sections --eh-frame-hdr \
            --no-undefined --allow-shlib-undefined -z max-page-size=4096 \
            "${objs[@]}" "$STUBS/libcrypto_openssl.z.so" "$STUBS/libsec_shared.z.so" \
            "$STUBS/libutils.z.so" "$STUBS/libc++.so" "$STUBS/libbegetutil.z.so" \
            "$STUBS/libhilog.so" "$STUBS/ld-musl-aarch64.so.1" -o "$DEST/$out_name"
    }
    link_auth "$N" "$G" "user_auth_tee"
    if [ "$svc" = "user_auth" ]; then
        link_auth libuser_auth_tee.z.so user_auth_tee ""
    fi
}

build_auth user_auth
build_auth pin_auth

ls -lh "$DEST"/*.so
