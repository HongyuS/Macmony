#!/bin/bash
# Inner container script invoked by stage_rootfs.sh inside the privileged
# aarch64-linux-musl Alpine builder container to stage runtime, drivers, chip,
# Mesa, overlay configs, /dev/msh_tee secrets, and patched musl onto rootfs.ext4.
set -euo pipefail

ROOTFS_NAME="${ROOTFS_NAME:?missing ROOTFS_NAME}"
VK_ICD="${VK_ICD:-auto}"
DISP_PORT="${DISP_PORT:-5000}"
UPDATE_IN_PLACE="${UPDATE_IN_PLACE:-0}"

MNT=/mnt/target
mkdir -p "$MNT"
LOOP_DEV=""
cleanup() {
    sync
    umount "$MNT" 2>/dev/null || true
    if [ -n "$LOOP_DEV" ]; then
        blockdev --flushbufs "$LOOP_DEV" 2>/dev/null || true
        losetup -d "$LOOP_DEV" 2>/dev/null || true
    fi
    sync
}
trap cleanup EXIT

LOOP_DEV="$(losetup -f)"
losetup "$LOOP_DEV" "/img/$ROOTFS_NAME"
mount -t ext4 -o rw,user_xattr "$LOOP_DEV" "$MNT"

ROOT="$MNT/root"
ORIG="$MNT/original"
RUN="$MNT/run"
[ -d "$ROOT/system/lib" ] || { echo "error: /root/system/lib missing in ext4 image" >&2; exit 1; }

DATA_INO_BEFORE=""
DATA_ENTRIES_BEFORE=""
if [ "$UPDATE_IN_PLACE" = "1" ]; then
    [ -d "$ROOT/data" ] || { echo "error: --update-in-place requires existing /root/data directory" >&2; exit 1; }
    DATA_INO_BEFORE="$(stat -c '%i' "$ROOT/data")"
    DATA_ENTRIES_BEFORE="$(ls -A "$ROOT/data" | wc -l | tr -d ' ')"
    echo "[stage_rootfs] --update-in-place active: preserving /root/data (ino=$DATA_INO_BEFORE entries=$DATA_ENTRIES_BEFORE)"
fi

mkdir -p "$ORIG" "$RUN" "$MNT/recovery/lib64"

# 1. Preserve pristine firmware originals before any mutation
backup_orig() {
    rel="$1"
    if [ -e "$ROOT/$rel" ] && [ ! -e "$ORIG/$rel" ]; then
        mkdir -p "$(dirname "$ORIG/$rel")"
        cp -a "$ROOT/$rel" "$ORIG/$rel"
    fi
}

backup_orig "system/lib/ld-musl-aarch64.so.1"
backup_orig "system/lib64/libluminance_ext.z.so"
backup_orig "chip_prod/etc/init/hdf_devhost.cfg"
backup_orig "chip_prod/etc/init/CameraDaemon.cfg"
backup_orig "vendor/etc/audio/audio_policy_config.xml"
backup_orig "system/etc/init/resource_schedule_service.cfg"
backup_orig "sys_prod/etc/graphic/hgm_policy_config.xml"
backup_orig "system/etc/storage_daemon/disk_config"
backup_orig "system/etc/disk_manager/disk_config"
backup_orig "system/etc/drm/drm_plugin_lazyloding.cfg"
backup_orig "system/profile/activation_lock.json"
backup_orig "vendor/lib64/hw/vendorGnssAdapter.so"

# 2. Move hardware vendor/etc/init aside for PC firmware
if [ -d "$ROOT/vendor/etc/init" ] && [ ! -e "$ROOT/vendor/etc/init.hw" ]; then
    mv "$ROOT/vendor/etc/init" "$ROOT/vendor/etc/init.hw"
fi
mkdir -p "$ROOT/vendor/etc/init"

# 3. Ensure top-level symlinks and standard runtime directories exist
ensure_link() {
    name="$1"; target="$2"
    [ -L "$ROOT/$name" ] || ln -sfn "$target" "$ROOT/$name"
}
ensure_link bin system/bin
ensure_link lib system/lib
ensure_link etc system/etc
ensure_link usr system/usr
ensure_link init system/bin/init
ensure_link chipset vendor

for d in data dev log mnt mnt/sandbox mnt/data storage config tmp updater eng_system eng_chipset module_update \
         dev/block dev/msh dev/msh_shaders dev/unix/socket dev/memcg dev/cpuset dev/cpuctl dev/__parameters__ data/log; do
    mkdir -p "$ROOT/$d"
done
chmod 1777 "$ROOT/tmp" "$ROOT/dev/msh_shaders"
chmod 0777 "$ROOT/dev/msh"

# 3b. Provision software security chip secrets (/dev/msh_tee)
if [ ! -f "$ROOT/dev/msh_tee/huks/root" ]; then
    echo "[stage_rootfs] provisioning /dev/msh_tee secrets and attestation certs..."
    TEE="$ROOT/dev/msh_tee"
    mkdir -p "$TEE/huks" "$TEE/user_auth" "$TEE/pin_auth"
    head -c 32 /dev/urandom > "$TEE/huks/root"
    head -c 64 /dev/urandom > "$TEE/huks/token"
    cp "$TEE/huks/token" "$TEE/user_auth/token"

    TSSL=/tmp/msh_tee_ssl
    rm -rf "$TSSL" && mkdir -p "$TSSL"
    WHO="msh software attestation (not a Huawei device)"
    cat > "$TSSL/sub.ext" <<'EXT'
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
EXT
    openssl genrsa -out "$TSSL/root.pem" 2048 2>/dev/null
    openssl req -x509 -new -key "$TSSL/root.pem" -sha256 -days 7300 \
        -subj "/O=$WHO/CN=msh Attestation Root" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -addext "subjectKeyIdentifier=hash" \
        -outform DER -out "$TEE/huks/root.der" 2>/dev/null
    openssl x509 -inform DER -in "$TEE/huks/root.der" -out "$TSSL/root.crt" 2>/dev/null

    openssl genrsa -out "$TSSL/ca.pem" 2048 2>/dev/null
    openssl req -new -key "$TSSL/ca.pem" -subj "/O=$WHO/CN=msh Attestation CA" -out "$TSSL/ca.csr" 2>/dev/null
    openssl x509 -req -in "$TSSL/ca.csr" -CA "$TSSL/root.crt" -CAkey "$TSSL/root.pem" -CAcreateserial \
        -sha256 -days 7200 -extfile "$TSSL/sub.ext" -outform DER -out "$TEE/huks/ca.der" 2>/dev/null
    openssl x509 -inform DER -in "$TEE/huks/ca.der" -out "$TSSL/ca.crt" 2>/dev/null

    openssl genrsa -out "$TSSL/dev.pem" 2048 2>/dev/null
    openssl req -new -key "$TSSL/dev.pem" -subj "/O=$WHO/CN=msh Software Device" -out "$TSSL/dev.csr" 2>/dev/null
    openssl x509 -req -in "$TSSL/dev.csr" -CA "$TSSL/ca.crt" -CAkey "$TSSL/ca.pem" -CAcreateserial \
        -sha256 -days 7200 -extfile "$TSSL/sub.ext" -outform DER -out "$TEE/huks/device.der" 2>/dev/null
    openssl rsa -traditional -in "$TSSL/dev.pem" -outform DER -out "$TEE/huks/device.key" 2>/dev/null

    openssl ecparam -name secp384r1 -genkey -noout -out "$TSSL/aroot.pem" 2>/dev/null
    openssl req -x509 -new -key "$TSSL/aroot.pem" -sha384 -days 7300 \
        -subj "/O=$WHO/CN=msh ECC Attestation Root" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -addext "subjectKeyIdentifier=hash" \
        -outform DER -out "$TEE/huks/anon_root.der" 2>/dev/null
    openssl x509 -inform DER -in "$TEE/huks/anon_root.der" -out "$TSSL/aroot.crt" 2>/dev/null

    openssl ecparam -name prime256v1 -genkey -noout -out "$TSSL/aca.pem" 2>/dev/null
    openssl req -new -key "$TSSL/aca.pem" -subj "/O=$WHO/CN=msh ECC Anonymous Attestation CA" -out "$TSSL/aca.csr" 2>/dev/null
    openssl x509 -req -in "$TSSL/aca.csr" -CA "$TSSL/aroot.crt" -CAkey "$TSSL/aroot.pem" -CAcreateserial \
        -sha384 -days 7200 -extfile "$TSSL/sub.ext" -outform DER -out "$TEE/huks/anon_ca.der" 2>/dev/null
    openssl x509 -inform DER -in "$TEE/huks/anon_ca.der" -out "$TSSL/aca.crt" 2>/dev/null
    openssl ec -in "$TSSL/aca.pem" -outform DER -out "$TEE/huks/anon_ca.key" 2>/dev/null

    openssl ecparam -name prime256v1 -genkey -noout -out "$TSSL/adev.pem" 2>/dev/null
    openssl req -new -key "$TSSL/adev.pem" -subj "/O=$WHO/CN=msh Attestation Service" -out "$TSSL/adev.csr" 2>/dev/null
    openssl x509 -req -in "$TSSL/adev.csr" -CA "$TSSL/aca.crt" -CAkey "$TSSL/aca.pem" -CAcreateserial \
        -sha256 -days 7200 -extfile "$TSSL/sub.ext" -outform DER -out "$TEE/huks/anon_dev.der" 2>/dev/null
    openssl ec -in "$TSSL/adev.pem" -outform DER -out "$TEE/huks/anon_dev.key" 2>/dev/null

    rm -rf "$TSSL"
    chmod -R a+rX "$TEE"
    chmod 0777 "$TEE/pin_auth"
fi

# 3c. Provision HarmonyOS PC runtime params, OOBE config, power_supply, net sysfs, and input nodes
if [ -d "$ROOT/sys_prod/etc/param" ]; then
    cat > "$ROOT/sys_prod/etc/param/msh.para" <<'PARA'
const.bootanimation.bootsound=0
persist.graphic.bootsound.enabled=0
const.graphics.rgba_1010108_supported=false
persist.sys.graphic.hdrimage.enabled=1
persist.sys.graphic.hdrvideo.enabled=1
rosen.hardCursor.enabled=1
PARA
fi
mkdir -p "$ROOT/sys_prod/etc/oobe"
printf '[{"key":"activation_lock","action":"delete"},{"key":"activation_lock_fail","action":"delete"},{"key":"recover_key","action":"delete"},{"key":"recovery_key_cloud","action":"delete"}]\n' \
    > "$ROOT/sys_prod/etc/oobe/oobe_page.json"

# Disable DRM lazy-load service lookup so browser copy-protection checks do not stall waiting for absent DRM drivers
mkdir -p "$ROOT/system/etc/drm"
printf '{"plugin_services":{"lazy_load_service":[]}}\n' \
    > "$ROOT/system/etc/drm/drm_plugin_lazyloding.cfg"
chmod 0644 "$ROOT/system/etc/drm/drm_plugin_lazyloding.cfg"

# Disable activation_lock SA (65920): from HarmonyOS 7.0.0.130 on, package install
# queries it and blocks waiting for Huawei cloud servers that never respond here.
mkdir -p "$ROOT/system/profile"
printf '{"process":"activation_lock","systemability":[]}\n' \
    > "$ROOT/system/profile/activation_lock.json"
chmod 0644 "$ROOT/system/profile/activation_lock.json"

if [ -f "$ROOT/sys_prod/etc/xml/compose_package_content.xml" ]; then
    backup_orig "sys_prod/etc/xml/compose_package_content.xml"
    sed 's/>yes</>no</g' "$ORIG/sys_prod/etc/xml/compose_package_content.xml" \
        > "$ROOT/sys_prod/etc/xml/compose_package_content.xml"
    chmod 0644 "$ROOT/sys_prod/etc/xml/compose_package_content.xml"
fi
if [ -f "$ROOT/sys_prod/etc/window/resources/display_manager_config.xml" ]; then
    backup_orig "sys_prod/etc/window/resources/display_manager_config.xml"
    sed 's|<dpi>[0-9][0-9]*</dpi>|<dpi>0</dpi>|' "$ORIG/sys_prod/etc/window/resources/display_manager_config.xml" \
        > "$ROOT/sys_prod/etc/window/resources/display_manager_config.xml"
    chmod 0644 "$ROOT/sys_prod/etc/window/resources/display_manager_config.xml"
fi

if [ "$UPDATE_IN_PLACE" != "1" ] || [ ! -e "$ROOT/dev/msh/zone" ]; then
    printf 'UTC\n' > "$ROOT/dev/msh/zone"
fi

# Virtual battery + AC supply so powermgr sees healthy 100% power
mkdir -p "$ROOT/sys/class/power_supply/battery" "$ROOT/sys/class/power_supply/usb"
for kv in "type:Battery" "present:1" "status:Full" "health:Good" "technology:Li-ion" \
          "temp:250" "voltage_now:4200000" "current_now:0" "current_avg:0" \
          "charge_counter:4000000" "charge_now:4000000" "charge_full:4000000" "capacity:100"; do
    printf '%s\n' "${kv#*:}" > "$ROOT/sys/class/power_supply/battery/${kv%%:*}"
done
printf 'Mains\n' > "$ROOT/sys/class/power_supply/usb/type"
printf '1\n' > "$ROOT/sys/class/power_supply/usb/online"

# Virtual net sysfs matching runtime/net.cc
for iface in lo eth0 wlan0 rmnet0; do
    d="$ROOT/sys/class/net/$iface"
    mkdir -p "$d/statistics"
    case "$iface" in
        lo)     addr="00:00:00:00:00:00"; mtu=65536; st="unknown"; tp=772; idx=1; fl="0x9" ;;
        eth0)   addr="02:6d:73:68:00:01"; mtu=1500;  st="up";      tp=1;   idx=2; fl="0x1003" ;;
        wlan0)  addr="02:6d:73:68:00:02"; mtu=1500;  st="up";      tp=1;   idx=3; fl="0x1003" ;;
        rmnet0) addr="02:6d:73:68:00:03"; mtu=1500;  st="up";      tp=1;   idx=4; fl="0x1003" ;;
    esac
    printf '%s\n' "$addr" > "$d/address"
    printf '%s\n' "$mtu"  > "$d/mtu"
    printf '1\n'          > "$d/carrier"
    printf '%s\n' "$st"   > "$d/operstate"
    printf '%s\n' "$tp"   > "$d/type"
    printf '1000\n'       > "$d/speed"
    printf 'full\n'       > "$d/duplex"
    printf '%s\n' "$idx"  > "$d/ifindex"
    printf '%s\n' "$fl"   > "$d/flags"
    for s in rx_bytes tx_bytes rx_packets tx_packets rx_errors tx_errors rx_dropped tx_dropped; do
        printf '0\n' > "$d/statistics/$s"
    done
done

# Virtual input devices (touchscreen event0, keys event1, keyboard event2, mouse event3, touchpad event4)
# matching runtime/dev.cc sticky-bit low 3-bit device kind encoding.
mkdir -p "$ROOT/dev/input" "$ROOT/sys/class/input" "$ROOT/sys/dev/char"
make_input_dev() {
    n="$1"; name="$2"; props="$3"
    prod=$((n < 2 ? 1 : n))
    idev="$ROOT/sys/devices/virtual/input/input$n"
    iev="$idev/event$n"
    mkdir -p "$iev"
    printf '%s\n' "$name" > "$idev/name"
    printf 'PRODUCT=6/1/%d/1\nNAME="%s"\nPHYS="msh/input%s"\n%s\n' "$prod" "$name" "$n" "$props" > "$idev/uevent"
    printf 'MAJOR=13\nMINOR=%d\nDEVNAME=input/event%s\n' "$((64 + n))" "$n" > "$iev/uevent"
    printf '13:%d\n' "$((64 + n))" > "$iev/dev"
    ln -sfn "../../../../../class/input" "$idev/subsystem"
    ln -sfn "../../../../../../class/input" "$iev/subsystem"
    ln -sfn "../../devices/virtual/input/input$n" "$ROOT/sys/class/input/input$n"
    ln -sfn "../../devices/virtual/input/input$n/event$n" "$ROOT/sys/class/input/event$n"
    ln -sfn "../../devices/virtual/input/input$n/event$n" "$ROOT/sys/dev/char/13:$((64 + n))"
    rm -f "$ROOT/dev/input/event$n"
    mkfifo "$ROOT/dev/input/event$n"
    chmod "$(printf '166%d' "$n")" "$ROOT/dev/input/event$n"
}
make_input_dev 0 "msh touch screen" "$(printf 'PROP=2\nEV=b\nKEY=400 0 0 0 0 0\nABS=260800000000003')"
if [ "$UPDATE_IN_PLACE" != "1" ] || [ ! -e "$ROOT/sys/devices/virtual/input/input0/size" ]; then
    printf '1280 800' > "$ROOT/sys/devices/virtual/input/input0/size"
    chmod 0666 "$ROOT/sys/devices/virtual/input/input0/size"
fi
make_input_dev 1 "msh keys" "$(printf 'PROP=0\nEV=3\nKEY=40000000 1e000000000000 0')"
make_input_dev 2 "msh keyboard" "$(printf 'PROP=0\nEV=100003\nKEY=1ffffffffffffff ffffffffffffffff ffffffffffffffff fffffffffffffffe')"
make_input_dev 3 "msh mouse" "$(printf 'PROP=0\nEV=7\nKEY=1f0000 0 0 0 0\nREL=1943')"
make_input_dev 4 "msh touchpad" "$(printf 'PROP=5\nEV=b\nKEY=e520 10000 0 0 0 0\nABS=260800000000003')"

# 4. Overlay vendor/etc configs, mask unsupported hardware services, and set up virtual USB sysfs (pc)
mkdir -p "$ROOT/vendor/etc" "$ROOT/vendor/bin" "$ROOT/vendor/lib64/passthrough/indirect" \
         "$ROOT/vendor/lib64/chipsetsdk" "$ROOT/vendor/etc/vulkan/icd.d" \
         "$ROOT/system/lib64/ndk" "$ROOT/system/etc/multimodalinput"

cp -f /repo/overlay/vendor_etc/fstab.msh "$ROOT/vendor/etc/fstab.msh"

python3 /repo/guest/runtime/patch_musl.py amend-init-cfg \
    --theirs "$ORIG/chip_prod/etc/init/hdf_devhost.cfg" \
    --ours /repo/overlay/vendor_etc/init.msh.cfg \
    --root "$ROOT" \
    --output "$ROOT/vendor/etc/init.msh.cfg" \
    --export "MACMONY_VK_ICD=$VK_ICD" \
    --export "MACMONY_DISP_TRANSPORT=vsock" \
    --export "MACMONY_DISP_VSOCK_PORT=$DISP_PORT" \
    --export "MACMONY_AUDIO_TRANSPORT=alsa" \
    --export "MACMONY_VIDEO_TRANSPORT=vsock" \
    --export "MACMONY_VIDEO_VSOCK_PORT=5003" \
    --export "MACMONY_FRAME_PROFILE=0"

for f in $(grep '\.cfg$' /repo/overlay/masked) /chip_prod/etc/init/CameraDaemon.cfg /chip_prod/etc/init/hdf_devhost.cfg; do
    rel="${f#/}"
    backup_orig "$rel"
    mkdir -p "$ROOT/$(dirname "$rel")"
    cp -f /repo/overlay/empty.cfg "$ROOT/$rel"
done

for f in $(grep -v '\.cfg$' /repo/overlay/masked | grep -v '^$'); do
    rel="${f#/}"
    backup_orig "$rel"
    rm -f "$ROOT/$rel"
done

G1="devices/virtual/gadget_usb/gadget0"
mkdir -p "$ROOT/sys/bus/usb/devices" "$ROOT/sys/class/gadget_usb" "$ROOT/sys/$G1"
echo DISCONNECTED > "$ROOT/sys/$G1/state"
ln -sfn "../../$G1" "$ROOT/sys/class/gadget_usb/gadget0"

G2="devices/virtual/dual_role_pd/port0"
mkdir -p "$ROOT/dev/bus/usb/001" "$ROOT/sys/class/dual_role_pd" "$ROOT/sys/$G2"
printf "ufp dfp" > "$ROOT/sys/$G2/supported_modes"
printf "dfp" > "$ROOT/sys/$G2/mode"
printf "host" > "$ROOT/sys/$G2/data_role"
printf "source" > "$ROOT/sys/$G2/power_role"
ln -sfn "../../$G2" "$ROOT/sys/class/dual_role_pd/port0"

cp -f /repo/overlay/multimodalinput/*.json "$ROOT/system/etc/multimodalinput/"

# 5. Amend firmware configs (audio_policy_config.xml, resource_schedule_service.cfg)
if [ -f "$ORIG/vendor/etc/audio/audio_policy_config.xml" ]; then
    python3 /repo/guest/runtime/patch_musl.py amend-audio \
        --input "$ORIG/vendor/etc/audio/audio_policy_config.xml" \
        --output "$ROOT/vendor/etc/audio/audio_policy_config.xml"
fi
if [ -f "$ORIG/system/etc/init/resource_schedule_service.cfg" ]; then
    python3 /repo/guest/runtime/patch_musl.py amend-rss \
        --input "$ORIG/system/etc/init/resource_schedule_service.cfg" \
        --output "$ROOT/system/etc/init/resource_schedule_service.cfg"
fi
if [ -f "$ORIG/sys_prod/etc/graphic/hgm_policy_config.xml" ]; then
    python3 /repo/guest/runtime/patch_musl.py amend-hgm \
        --input "$ORIG/sys_prod/etc/graphic/hgm_policy_config.xml" \
        --output "$ROOT/sys_prod/etc/graphic/hgm_policy_config.xml"
fi

# 5b. Register PCIe XHCI USB mass-storage sysPaths in storage_daemon & disk_manager
#     (narrowed to */usb* so Virtio-BLK /dev/vda rootfs is never matched as removable storage).
for dc in system/etc/storage_daemon/disk_config system/etc/disk_manager/disk_config; do
    if [ -f "$ORIG/$dc" ]; then
        cp -f "$ORIG/$dc" "$ROOT/$dc"
        cat >> "$ROOT/$dc" <<'DISKCFG'
sysPattern /devices/platform/40000000.pci/pci0000:00/*/usb* label disk flag 0
sysPattern /devices/pci0000:00/*/usb* label disk flag 0
DISKCFG
    fi
done

# 6. Patch ld-musl-aarch64.so.1 -> patched binary + companion .stubs
python3 /repo/guest/runtime/patch_musl.py patch-musl \
    --input "$ORIG/system/lib/ld-musl-aarch64.so.1" \
    --output "$ROOT/system/lib/ld-musl-aarch64.so.1" \
    --stubs "$ROOT/system/lib/ld-musl-aarch64.so.1.stubs" \
    --entry-file /stage/runtime/msh.entry \
    --calls-file /repo/runtime/calls.h
chmod 0755 "$ROOT/system/lib/ld-musl-aarch64.so.1"
chmod 0644 "$ROOT/system/lib/ld-musl-aarch64.so.1.stubs"

# 7. Install msh, drivers, chip, Mesa lavapipe + deps, and Mesa Zink/EGL
cp -f /stage/runtime/msh "$MNT/msh"
chmod 0755 "$MNT/msh"

cp -f /stage/drivers/bin/hdfload /stage/drivers/bin/msh_zone /stage/drivers/bin/msh_follow "$ROOT/vendor/bin/"
chmod 0755 "$ROOT/vendor/bin/hdfload" "$ROOT/vendor/bin/msh_zone" "$ROOT/vendor/bin/msh_follow"
if [ -f /stage/drivers/bin/venus_smoke ]; then
    cp -f /stage/drivers/bin/venus_smoke "$ROOT/vendor/bin/venus_smoke"
    chmod 0755 "$ROOT/vendor/bin/venus_smoke"
fi
if [ -f /stage/drivers/bin/zink_egl_smoke ]; then
    cp -f /stage/drivers/bin/zink_egl_smoke "$ROOT/vendor/bin/zink_egl_smoke"
    chmod 0755 "$ROOT/vendor/bin/zink_egl_smoke"
fi
for bin in macmony_clipd macmony_pointerd macmony_sysd audio_alsa_smoke net_smoke; do
    if [ -f "/stage/drivers/bin/$bin" ]; then
        cp -f "/stage/drivers/bin/$bin" "$ROOT/vendor/bin/$bin"
        chmod 0755 "$ROOT/vendor/bin/$bin"
    fi
done
if [ -f /stage/drivers/bin/macmony_inputd ]; then
    cp -f /stage/drivers/bin/macmony_inputd "$MNT/macmony_inputd"
    chmod 0755 "$MNT/macmony_inputd"
fi
if [ -f /stage/drivers/bin/macmony_sideloadd ]; then
    cp -f /stage/drivers/bin/macmony_sideloadd "$MNT/macmony_sideloadd"
    chmod 0755 "$MNT/macmony_sideloadd"
fi
cp -a /stage/drivers/vendor/lib64/. "$ROOT/vendor/lib64/"
# Remove legacy top-level vendorGnssAdapter.so from older staged images (now installed under hw/).
rm -f "$ROOT/vendor/lib64/vendorGnssAdapter.so"
if [ -f /stage/drivers/system/lib64/libluminance_ext.z.so ]; then
    cp -f /stage/drivers/system/lib64/libluminance_ext.z.so "$ROOT/system/lib64/libluminance_ext.z.so"
    chmod 0644 "$ROOT/system/lib64/libluminance_ext.z.so"
fi
cp -f /stage/drivers/bin/libteec.so "$ROOT/system/lib64/ndk/libteec.so"
cp -f /stage/chip/out/libuser_auth_tee.z.so "$ROOT/system/lib64/ndk/libuser_auth_tee.z.so"
chmod 0644 "$ROOT/system/lib64/ndk/libuser_auth_tee.z.so"
cp -f /stage/drivers/bin/libmsh_recovery.so "$MNT/recovery/lib64/libmsh_recovery.so"

cp -f /stage/chip/out/libpin_auth_interface_service_3.0.z.so \
      /stage/chip/out/libuser_auth_interface_service_4.1.z.so \
      "$ROOT/vendor/lib64/"
cp -f /stage/chip/out/libhuks_ca_hdi.z.so "$ROOT/vendor/lib64/passthrough/indirect/"

for f in /stage/mesa/out/lib*.so*; do
    [ -f "$f" ] && cp -f "$f" "$ROOT/vendor/lib64/passthrough/"
done

for f in /stage/mesa/out/gles/*_impl.so /stage/mesa/out/gles/libgallium*.so; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    cp -f "$f" "$ROOT/vendor/lib64/passthrough/$base"
    ln -sfn "../passthrough/$base" "$ROOT/vendor/lib64/chipsetsdk/$base"
done

# Back up firmware Vulkan ICD manifests and remove non-v210 entries (e.g. vulkan_driver_v350.json)
# so the Vulkan loader only enumerates Macmony's vulkan.msh.so ICD.
if [ -d "$ROOT/vendor/etc/vulkan/icd.d" ]; then
    for icd_json in "$ROOT/vendor/etc/vulkan/icd.d"/*.json; do
        [ -e "$icd_json" ] || [ -L "$icd_json" ] || continue
        [ -d "$icd_json" ] && continue
        icd_base="$(basename "$icd_json")"
        backup_orig "vendor/etc/vulkan/icd.d/$icd_base"
        if [ "$icd_base" != "vulkan_driver_v210.json" ]; then
            rm -f "$icd_json"
        fi
    done
fi

printf '{"file_format_version":"1.0","ICD":{"library_path":"/vendor/lib64/passthrough/vulkan.msh.so","api_version":"1.3.231"}}\n' \
    > "$ROOT/vendor/etc/vulkan/icd.d/vulkan_driver_v210.json"
chmod 0644 "$ROOT/vendor/etc/vulkan/icd.d/vulkan_driver_v210.json"

if [ -f /stage/tests/vsock_smoke_client ]; then
    cp -f /stage/tests/vsock_smoke_client "$MNT/vsock_smoke_client"
    chmod 0755 "$MNT/vsock_smoke_client"
fi
if [ -f /stage/tests/venus_smoke ]; then
    cp -f /stage/tests/venus_smoke "$MNT/venus_smoke"
    chmod 0755 "$MNT/venus_smoke"
fi

# 8. Install VM boot entrypoint
cp -f /repo/guest/runtime/macmony-boot.sh "$MNT/macmony-boot.sh"
chmod 0755 "$MNT/macmony-boot.sh"

if [ "$UPDATE_IN_PLACE" = "1" ]; then
    DATA_INO_AFTER="$(stat -c '%i' "$ROOT/data")"
    DATA_ENTRIES_AFTER="$(ls -A "$ROOT/data" | wc -l | tr -d ' ')"
    if [ "$DATA_INO_BEFORE" != "$DATA_INO_AFTER" ]; then
        echo "error: /root/data inode changed during --update-in-place ($DATA_INO_BEFORE -> $DATA_INO_AFTER)" >&2
        exit 1
    fi
    echo "[stage_rootfs] --update-in-place verified: /root/data preserved (ino=$DATA_INO_AFTER entries=$DATA_ENTRIES_BEFORE->$DATA_ENTRIES_AFTER)"
fi

echo "[stage_rootfs] verification summary:"
ls -lh "$MNT/msh" "$MNT/macmony-boot.sh" \
    "$ROOT/dev/msh_tee/huks/root" \
    "$ROOT/system/lib/ld-musl-aarch64.so.1" \
    "$ROOT/system/lib/ld-musl-aarch64.so.1.stubs" \
    "$ROOT/vendor/lib64/passthrough/vulkan.msh.so" \
    "$ROOT/vendor/lib64/libdisplay_composer_vdi_impl.z.so" \
    "$ROOT/vendor/lib64/libaudio_primary_impl.z.so" \
    "$ROOT/vendor/lib64/passthrough/indirect/libOMX_Core.z.so" \
    "$ROOT/vendor/lib64/passthrough/libgralloc_priv.z.so" \
    "$ROOT/vendor/lib64/hw/vendorGnssAdapter.so" \
    "$ROOT/vendor/bin/macmony_clipd" \
    "$ROOT/vendor/bin/macmony_pointerd" \
    "$ROOT/vendor/bin/macmony_sysd" \
    "$ROOT/vendor/bin/audio_alsa_smoke" \
    "$ROOT/vendor/bin/net_smoke"
ls -lh "$ROOT/vendor/lib64/passthrough/libvulkan_lvp.so" \
    "$ROOT/vendor/lib64/passthrough/libvulkan_virtio.so" \
    "$MNT/macmony_sideloadd" 2>/dev/null || true
