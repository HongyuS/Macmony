#!/bin/sh
# Guest VM HarmonyOS boot entrypoint (/mnt/rootfs/macmony-boot.sh).
# Invoked by initramfs /init outside msh (no chroot/switch_root) with
# /mnt/rootfs mounted RW from the HarmonyOS PC ext4 disk image.
set -eu

ROOTFS="${MACMONY_ROOTFS:-/mnt/rootfs}"
ROOT="$ROOTFS/root"
RUN="$ROOTFS/run"
MSH="$ROOTFS/msh"

export PATH="/bin:/sbin:/usr/bin:/usr/sbin"
export MACMONY_VK_ICD="${MACMONY_VK_ICD:-auto}"
export MACMONY_DISP_TRANSPORT="${MACMONY_DISP_TRANSPORT:-vsock}"
export MACMONY_DISP_VSOCK_PORT="${MACMONY_DISP_VSOCK_PORT:-5000}"
export MACMONY_AUDIO_TRANSPORT="${MACMONY_AUDIO_TRANSPORT:-alsa}"
export MACMONY_VIDEO_TRANSPORT="${MACMONY_VIDEO_TRANSPORT:-vsock}"
export MACMONY_VIDEO_VSOCK_PORT="${MACMONY_VIDEO_VSOCK_PORT:-5003}"
export MACMONY_CLIP_VSOCK_PORT="${MACMONY_CLIP_VSOCK_PORT:-5002}"
export MACMONY_CAM_VSOCK_PORT="${MACMONY_CAM_VSOCK_PORT:-5006}"

# Allow kernel cmdline overrides without restaging rootfs:
#   macmony.vk_icd=<path|auto>      select backend Vulkan ICD
#   macmony.smoke=venus|lvp|zink    run standalone guest GPU smoke test under msh and exit
#   macmony.display_size=WxH        update virtual touchscreen coordinate range
#   macmony.dpi=<80..640|0>         configure HarmonyOS display_manager_config.xml DPI (0 = HWC physical size)
#   macmony.hilog_serial=0|1        stream filtered hilog to serial console (default 0; auto-1 with frame_profile=1)
SMOKE_MODE=""
DISPLAY_SIZE=""
DISPLAY_DPI=""
FRAME_PROFILE=""
HILOG_SERIAL="0"
if [ -r /proc/cmdline ]; then
    for arg in $(cat /proc/cmdline); do
        case "$arg" in
            macmony.vk_icd=*)
                MACMONY_VK_ICD="${arg#macmony.vk_icd=}"
                export MACMONY_VK_ICD
                if [ -f "$ROOT/vendor/etc/init.msh.cfg" ]; then
                    sed -i "s|export MACMONY_VK_ICD .*\"|export MACMONY_VK_ICD $MACMONY_VK_ICD\"|" "$ROOT/vendor/etc/init.msh.cfg" || true
                fi
                ;;
            macmony.frame_profile=*)
                FRAME_PROFILE="${arg#macmony.frame_profile=}"
                if [ "$FRAME_PROFILE" = "1" ]; then
                    HILOG_SERIAL="1"
                fi
                ;;
            macmony.hilog_serial=*)
                HILOG_SERIAL="${arg#macmony.hilog_serial=}"
                ;;
            macmony.smoke=*)
                SMOKE_MODE="${arg#macmony.smoke=}"
                ;;
            macmony.display_size=*)
                DISPLAY_SIZE="${arg#macmony.display_size=}"
                ;;
            macmony.dpi=*)
                val="${arg#macmony.dpi=}"
                case "$val" in
                    ''|*[!0-9]*) ;;
                    *) DISPLAY_DPI="$val" ;;
                esac
                ;;
        esac
    done
fi

if [ -n "$DISPLAY_SIZE" ] && [ -d "$ROOT/sys/devices/virtual/input/input0" ]; then
    W="${DISPLAY_SIZE%x*}"
    H="${DISPLAY_SIZE#*x}"
    if [ -n "$W" ] && [ -n "$H" ] && [ "$W" != "$DISPLAY_SIZE" ]; then
        printf '%s %s' "$W" "$H" > "$ROOT/sys/devices/virtual/input/input0/size"
    fi
fi

if [ -f "$ROOT/vendor/etc/init.msh.cfg" ]; then
    if [ "$FRAME_PROFILE" = "1" ]; then
        export MACMONY_FRAME_PROFILE=1
        sed -i "s|export MACMONY_FRAME_PROFILE .*\"|export MACMONY_FRAME_PROFILE 1\"|" "$ROOT/vendor/etc/init.msh.cfg" || true
    elif [ -n "$FRAME_PROFILE" ]; then
        sed -i "s|export MACMONY_FRAME_PROFILE .*\"|export MACMONY_FRAME_PROFILE 0\"|" "$ROOT/vendor/etc/init.msh.cfg" || true
    fi
fi

# Configure display DPI in display_manager_config.xml before init starts:
# 0 delegates to HWC GetDisplayCapability physical dimensions (from MDISP_HELLO dpi),
# while an explicit 80..640 value pins HarmonyOS window_manager DPI directly.
if [ -f "$ROOT/sys_prod/etc/window/resources/display_manager_config.xml" ]; then
    CFG_DPI=0
    if [ -n "$DISPLAY_DPI" ]; then
        if [ "$DISPLAY_DPI" -eq 0 ] || { [ "$DISPLAY_DPI" -ge 80 ] && [ "$DISPLAY_DPI" -le 640 ]; }; then
            CFG_DPI="$DISPLAY_DPI"
        fi
    fi
    sed -i "s|<dpi>[0-9][0-9]*</dpi>|<dpi>${CFG_DPI}</dpi>|" "$ROOT/sys_prod/etc/window/resources/display_manager_config.xml" 2>/dev/null || true
fi

# Ensure DRM render/card, ALSA sound, and FUSE nodes are accessible to guest services
if [ -d /dev/dri ]; then
    chmod 0666 /dev/dri/* 2>/dev/null || true
fi
if [ -d /dev/snd ]; then
    chmod 0666 /dev/snd/* 2>/dev/null || true
fi
if [ -e /dev/fuse ]; then
    chmod 0666 /dev/fuse 2>/dev/null || true
fi

# Sync guest network state into HarmonyOS rootfs (/etc/resolv.conf and $RUN/net).
# Supports both --network none (no eth0) and live cable plug/unplug via
# /sys/class/net/eth0/carrier (0 = unplugged/offline, 1 = plugged/online).
LAST_NET_STATE=""
LAST_MSH_NET=""

eth0_has_carrier() {
    [ -d /sys/class/net/eth0 ] || return 1
    [ "$(cat /sys/class/net/eth0/carrier 2>/dev/null || echo 0)" = "1" ]
}

sync_guest_network() {
    mkdir -p "$RUN" "$ROOT/system/etc"
    if [ ! -d /sys/class/net/eth0 ] || ! eth0_has_carrier; then
        REASON="carrier_down"
        [ ! -d /sys/class/net/eth0 ] && REASON="no_eth0"
        killall udhcpc 2>/dev/null || true
        if [ -d /sys/class/net/eth0 ]; then
            ip addr flush dev eth0 2>/dev/null || true
            ip route flush dev eth0 2>/dev/null || true
        fi
        rm -f /run/macmony-net.conf 2>/dev/null || true
        : > /etc/resolv.conf 2>/dev/null || true
        : > "$ROOT/system/etc/resolv.conf" 2>/dev/null || true
        printf '0 0 0 0 0\n' > "$RUN/.net.tmp" 2>/dev/null && \
            mv -f "$RUN/.net.tmp" "$RUN/net" 2>/dev/null || true
        if [ "$LAST_NET_STATE" != "offline" ]; then
            echo "MACMONY_NET_STATE=offline reason=$REASON"
            LAST_NET_STATE="offline"
            LAST_MSH_NET=""
        fi
        return 0
    fi

    # eth0 has live carrier: acquire DHCP lease if not yet populated (e.g. live cable plug-in)
    if [ ! -s /run/macmony-net.conf ] && [ -x /etc/udhcpc.script ]; then
        ip link set eth0 up 2>/dev/null || ifconfig eth0 up 2>/dev/null || true
        udhcpc -i eth0 -t 3 -T 1 -n -q -s /etc/udhcpc.script >/dev/null 2>&1 || true
    fi
    if [ -s /etc/resolv.conf ]; then
        cp -f /etc/resolv.conf "$ROOT/system/etc/resolv.conf" 2>/dev/null || true
    elif [ ! -s "$ROOT/system/etc/resolv.conf" ]; then
        printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > "$ROOT/system/etc/resolv.conf" 2>/dev/null || true
    fi
    if [ -r /run/macmony-net.conf ]; then
        MSH_NET=""
        . /run/macmony-net.conf 2>/dev/null || true
        if [ -n "$MSH_NET" ]; then
            # Allow macmony_sysd (port 5005) to select host network mode:
            # 2 = Wi-Fi (wlan0 via /dev/msh/wifi), 1 = Ethernet (eth0), 0 = Offline.
            # Defaults to 1 (Ethernet) when /dev/msh/net_mode is not yet populated.
            NET_KIND="1"
            if [ -r "$ROOT/dev/msh/net_mode" ]; then
                MODE_VAL="$(tr -dc '0-9' < "$ROOT/dev/msh/net_mode" 2>/dev/null || true)"
                case "$MODE_VAL" in
                    0|1|2) NET_KIND="$MODE_VAL" ;;
                esac
            fi
            if [ "$NET_KIND" = "0" ]; then
                EFF_MSH_NET="0 0 0 0 0"
            else
                set -- $MSH_NET
                if [ $# -ge 4 ]; then
                    EFF_MSH_NET="$1 $2 $3 $4 $NET_KIND"
                else
                    EFF_MSH_NET="$MSH_NET"
                fi
            fi
            if [ "$EFF_MSH_NET" != "$LAST_MSH_NET" ] || [ "$LAST_NET_STATE" != "online" ]; then
                printf '%s\n' "$EFF_MSH_NET" > "$RUN/.net.tmp" 2>/dev/null && \
                    mv -f "$RUN/.net.tmp" "$RUN/net" 2>/dev/null || true
                echo "MACMONY_NET_STATE=online kind=$NET_KIND msh_net=$EFF_MSH_NET"
                LAST_NET_STATE="online"
                LAST_MSH_NET="$EFF_MSH_NET"
            fi
            return 0
        fi
    fi
    # Carrier is up but DHCP lease not yet acquired: keep offline honestly until next poll.
    printf '0 0 0 0 0\n' > "$RUN/.net.tmp" 2>/dev/null && \
        mv -f "$RUN/.net.tmp" "$RUN/net" 2>/dev/null || true
}
sync_guest_network

if [ -n "$SMOKE_MODE" ]; then
    echo "MACMONY_SMOKE_START mode=$SMOKE_MODE"
    ls -la /dev/dri /dev/snd 2>&1 || true
    if [ "$SMOKE_MODE" = "peripherals" ] || [ "$SMOKE_MODE" = "net" ] || [ "$SMOKE_MODE" = "audio" ] || [ "$SMOKE_MODE" = "clip" ]; then
        SMOKE_RC=0
        if [ "$SMOKE_MODE" = "peripherals" ] || [ "$SMOKE_MODE" = "net" ]; then
            echo "=== SMOKE NET (virtio-net NAT + DNS + TCP) ==="
            # Wait briefly if udhcpc backgrounded before acquiring a lease
            for _ in 1 2 3 4 5 6 7 8 9 10; do
                [ -r /run/macmony-net.conf ] && break
                sleep 0.3
            done
            sync_guest_network
            "$MSH" "$ROOT" /vendor/bin/net_smoke /vendor/bin/net_smoke --fallback-resolv || SMOKE_RC=$?
        fi
        if [ "$SMOKE_MODE" = "peripherals" ] || [ "$SMOKE_MODE" = "audio" ]; then
            echo "=== SMOKE AUDIO (virtio-snd ALSA + audio VDI) ==="
            "$MSH" "$ROOT" /vendor/bin/audio_alsa_smoke /vendor/bin/audio_alsa_smoke || SMOKE_RC=$?
        fi
        if [ "$SMOKE_MODE" = "peripherals" ] || [ "$SMOKE_MODE" = "clip" ]; then
            echo "=== SMOKE CLIPBOARD (AF_VSOCK port $MACMONY_CLIP_VSOCK_PORT) ==="
            "$MSH" "$ROOT" /vendor/bin/macmony_clipd /vendor/bin/macmony_clipd --smoke-vsock || SMOKE_RC=$?
        fi
        if [ "$SMOKE_RC" -ne 0 ]; then
            echo "MACMONY_PERIPHERALS_SMOKE_FAIL mode=$SMOKE_MODE rc=$SMOKE_RC"
            exit "$SMOKE_RC"
        fi
        echo "MACMONY_PERIPHERALS_SMOKE_PASS mode=$SMOKE_MODE"
        exit 0
    fi
    if [ "$SMOKE_MODE" = "zink" ]; then
        echo "=== SMOKE ZINK + EGL/GLES3 (MACMONY_VK_ICD=$MACMONY_VK_ICD) ==="
        mkdir -p "$RUN" "$ROOT/dev/msh_shaders"
        chmod 1777 "$ROOT/dev/msh_shaders" "$ROOT/tmp" 2>/dev/null || true
        BIND_VK=0
        if [ -f "$ROOT/vendor/lib64/passthrough/smoke/libvulkan.so" ] && [ -f "$ROOT/system/lib64/libvulkan.so" ]; then
            if mount --bind "$ROOT/vendor/lib64/passthrough/smoke/libvulkan.so" "$ROOT/system/lib64/libvulkan.so" 2>/dev/null; then
                BIND_VK=1
            fi
        fi
        ZINK_RC=0
        MACMONY_VK_ICD="${MACMONY_VK_ICD:-/vendor/lib64/passthrough/libvulkan_virtio.so}" \
        VN_DEBUG="${VN_DEBUG:-init}" \
            "$MSH" "$ROOT" /vendor/bin/zink_egl_smoke /vendor/bin/zink_egl_smoke || ZINK_RC=$?
        if [ "$BIND_VK" -eq 1 ]; then
            umount "$ROOT/system/lib64/libvulkan.so" 2>/dev/null || true
        fi
        if [ "$ZINK_RC" -ne 0 ]; then
            echo "MACMONY_ZINK_SMOKE_FAIL rc=$ZINK_RC"
            exit "$ZINK_RC"
        fi
        echo "MACMONY_ZINK_SMOKE_PASS"
        exit 0
    fi
    case "$SMOKE_MODE" in
        venus) BACKEND="/vendor/lib64/passthrough/libvulkan_virtio.so" ;;
        lvp)   BACKEND="/vendor/lib64/passthrough/libvulkan_lvp.so" ;;
        *)     BACKEND="$SMOKE_MODE" ;;
    esac
    echo "=== SMOKE DIRECT ($BACKEND) ==="
    VN_DEBUG="${VN_DEBUG:-init}" "$MSH" "$ROOT" /vendor/bin/venus_smoke /vendor/bin/venus_smoke --icd "$BACKEND"
    echo "=== SMOKE FRONTEND (vulkan.msh.so -> $BACKEND) ==="
    VN_DEBUG="${VN_DEBUG:-init}" "$MSH" "$ROOT" /vendor/bin/venus_smoke /vendor/bin/venus_smoke --icd /vendor/lib64/passthrough/vulkan.msh.so --backend "$BACKEND"
    echo "MACMONY_VENUS_SMOKE_PASS mode=$SMOKE_MODE"
    exit 0
fi

echo "MACMONY_BOOT_START root=$ROOT vk_icd=$MACMONY_VK_ICD disp=$MACMONY_DISP_TRANSPORT:$MACMONY_DISP_VSOCK_PORT"

[ -x "$MSH" ] || { echo "MACMONY_BOOT_ERR missing executable $MSH"; exit 1; }
[ -x "$ROOT/system/bin/init" ] || { echo "MACMONY_BOOT_ERR missing $ROOT/system/bin/init"; exit 1; }
[ -f "$ROOT/system/lib/ld-musl-aarch64.so.1.stubs" ] || { echo "MACMONY_BOOT_ERR missing patched musl stubs"; exit 1; }

mkdir -p "$RUN" "$ROOT/dev/msh" "$ROOT/dev/msh_shaders" "$ROOT/data/log"
chmod 1777 "$ROOT/dev/msh_shaders" "$ROOT/tmp" 2>/dev/null || true
chmod 0777 "$ROOT/dev/msh" 2>/dev/null || true

# Raise AF_UNIX datagram queue depth and socket buffer caps so msh's binder
# FD-passing datagram socket (SOCK_DGRAM) never deadlocks in unix_wait_for_peer
# when a single transaction or burst carries >10 FDs (mainline Linux default is 10).
if [ -w /proc/sys/net/unix/max_dgram_qlen ]; then
    echo 1024 > /proc/sys/net/unix/max_dgram_qlen || true
fi
if [ -w /proc/sys/net/core/rmem_max ]; then
    echo 8388608 > /proc/sys/net/core/rmem_max || true
fi
if [ -w /proc/sys/net/core/wmem_max ]; then
    echo 8388608 > /proc/sys/net/core/wmem_max || true
fi

# Clean stale runtime files and per-boot dev/unix + dev/block + dev/__parameters__ state
rm -rf "$ROOT/dev/unix" "$ROOT/dev/block" "$ROOT/dev/__parameters__"
mkdir -p "$ROOT/dev/unix/socket" "$ROOT/dev/block" "$ROOT/dev/__parameters__" "$ROOT/dev/memcg" "$ROOT/dev/cpuset" "$ROOT/dev/cpuctl"
rm -f "$RUN/arena" "$RUN/rt.log" "$RUN/kmsg" "$RUN"/ns.*
: > "$RUN/rt.log"
: > "$RUN/kmsg"

# Keep all five virtual input FIFOs, pointer FIFO, and sys_sync FIFO open RW
# so multimodalinput, macmony_pointerd, and macmony_sysd never receive EOF.
rm -f "$ROOT/dev/msh/pointer.fifo" "$ROOT/dev/msh/sys_sync.fifo" \
      "$ROOT/dev/msh/display_info" "$ROOT/dev/msh/display_info.tmp" \
      "$ROOT/dev/msh/cursor_pos.shm" "$ROOT/dev/msh/gnss.sock" \
      "$ROOT/dev/msh/uevent.next" "$ROOT/dev/msh/net_mode" "$ROOT/dev/msh/wifi"
mkfifo "$ROOT/dev/msh/pointer.fifo" "$ROOT/dev/msh/sys_sync.fifo" 2>/dev/null || true
chmod 0666 "$ROOT/dev/msh/pointer.fifo" "$ROOT/dev/msh/sys_sync.fifo" 2>/dev/null || true
exec 3<>"$ROOT/dev/msh/sys_sync.fifo" 2>/dev/null || true
exec 4<>"$ROOT/dev/input/event4" 2>/dev/null || true
exec 5<>"$ROOT/dev/msh/pointer.fifo" 2>/dev/null || true
exec 6<>"$ROOT/dev/input/event0" 2>/dev/null || true
exec 7<>"$ROOT/dev/input/event1" 2>/dev/null || true
exec 8<>"$ROOT/dev/input/event2" 2>/dev/null || true
exec 9<>"$ROOT/dev/input/event3" 2>/dev/null || true

# Instant event-driven relay from macmony_sysd (inside msh) to $RUN/{uevent,net}
# watched by msh -d inotify (uev_tell / net_changed) plus direct graceful shutdown
# ("s") without injecting ACPI KEY_POWER into HarmonyOS lockscreen/powermgr.
BOOT_SH_PID=$$
SYS_SYNC_PID=""
(
    while IFS= read -r cmd <&3; do
        case "$cmd" in
            u*)
                if [ -f "$ROOT/dev/msh/uevent.next" ]; then
                    mv -f "$ROOT/dev/msh/uevent.next" "$RUN/uevent" 2>/dev/null || true
                fi
                ;;
            n*)
                LAST_MSH_NET=""
                sync_guest_network
                ;;
            s*)
                echo "MACMONY_SYSD_SHUTDOWN_RECEIVED target_pid=$BOOT_SH_PID"
                kill -TERM "$BOOT_SH_PID" 2>/dev/null || true
                break
                ;;
        esac
    done
) &
SYS_SYNC_PID=$!

# Bind-mount host shared folder (/mnt/shared) into HarmonyOS File Manager user directory.
SHARED_BIND_DIR=""
if grep -q ' /mnt/shared ' /proc/mounts 2>/dev/null; then
    SHARED_TARGET="$ROOT/data/service/el2/100/hmdfs/account/files/Docs/Shared"
    mkdir -p "$SHARED_TARGET" 2>/dev/null || true
    if mount --bind /mnt/shared "$SHARED_TARGET" 2>/dev/null; then
        SHARED_BIND_DIR="$SHARED_TARGET"
        if awk '$2 == "/mnt/shared" { print $4 }' /proc/mounts 2>/dev/null | grep -qE '(^|,)ro(,|$)'; then
            mount -o remount,bind,ro "$SHARED_TARGET" 2>/dev/null || true
            echo "MACMONY_SHARED_BOUND target=$SHARED_TARGET mode=ro"
        else
            echo "MACMONY_SHARED_BOUND target=$SHARED_TARGET mode=rw"
        fi
    else
        echo "MACMONY_SHARED_BIND_WARN failed to bind /mnt/shared onto $SHARED_TARGET"
    fi
fi

# Start host-to-guest AF_VSOCK input bridge daemon (port 5001 -> event0..3)
INPUTD_PID=""
if [ -x "$ROOTFS/macmony_inputd" ]; then
    "$ROOTFS/macmony_inputd" "$ROOT" &
    INPUTD_PID=$!
fi

# Apply staged sideload trust certificates before msh/init starts, then launch sideload daemon (port 5004)
SIDELOADD_PID=""
if [ -x "$ROOTFS/macmony_sideloadd" ]; then
    if [ -f /mnt/sideload/trust/sideload_trust.json ]; then
        "$ROOTFS/macmony_sideloadd" --apply-trust "$ROOT" /mnt/sideload/trust/sideload_trust.json || true
    fi
    "$ROOTFS/macmony_sideloadd" "$ROOTFS" &
    SIDELOADD_PID=$!
fi

# Refresh guest network config (preserving DHCP state from initramfs)
sync_guest_network

# 1. Start msh arena/binder daemon
echo "MACMONY_MSH_DAEMON_START"
"$MSH" -d "$ROOT" &
DAEMON_PID=$!

# Wait up to 5s for arena readiness
READY=0
for i in $(seq 1 50); do
    if [ -s "$RUN/arena" ] && grep -q "msh: ready" "$RUN/rt.log" 2>/dev/null; then
        READY=1
        break
    fi
    if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
        echo "MACMONY_BOOT_ERR msh daemon exited early"
        cat "$RUN/rt.log" 2>/dev/null || true
        exit 1
    fi
    sleep 0.1
done
if [ "$READY" -ne 1 ]; then
    echo "MACMONY_BOOT_ERR timed out waiting for msh -d arena"
    cat "$RUN/rt.log" 2>/dev/null || true
    kill "$DAEMON_PID" 2>/dev/null || true
    exit 1
fi
echo "MACMONY_MSH_DAEMON_READY pid=$DAEMON_PID"

# 2. Stream msh runtime logs to serial console (BusyBox-safe, no sed -u)
tail -f "$RUN/rt.log" 2>/dev/null &
TAIL_RT_PID=$!

# 3. Launch HarmonyOS init as virtual PID 1 under msh (matching Main.java)
echo "MACMONY_OHOS_INIT_START"
"$MSH" "1$ROOT" /system/bin/init /bin/init --second-stage 0 &
INIT_PID=$!

# 4. Poll boot status, render_service/composer_host liveness, and hilog
BOOT_DONE=0
RS_REPORTED=0
COMP_REPORTED=0
HILOG_STARTED=0
HILOG_PID=""
BG_CNT=0
BG_LIMIT_SET=0

find_ohos_pid() {
    target="$1"
    for p in /proc/[0-9]*; do
        [ -r "$p/cmdline" ] || continue
        if tr '\0' ' ' < "$p/cmdline" 2>/dev/null | grep -q "$target"; then
            echo "${p#/proc/}"
            return 0
        fi
    done
    return 1
}

SHUTDOWN_REQ=0
trap 'SHUTDOWN_REQ=1' TERM INT

ELAPSED=0
while [ "$SHUTDOWN_REQ" -eq 0 ] && kill -0 "$INIT_PID" 2>/dev/null; do
    sleep 2 &
    SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null || true
    [ "$SHUTDOWN_REQ" -eq 1 ] && break
    ELAPSED=$((ELAPSED + 2))

    # Monitor live eth0 carrier changes (host cable plug/unplug or async DHCP)
    if eth0_has_carrier; then
        if [ "$LAST_NET_STATE" != "online" ]; then
            sync_guest_network
        fi
    else
        if [ "$LAST_NET_STATE" != "offline" ]; then
            sync_guest_network
        fi
    fi

    # Start hilog streamer once hilogd is up ONLY when macmony.hilog_serial=1
    # (or macmony.frame_profile=1) is requested on kernel cmdline; keeps
    # interactive desktop sessions free of continuous hilog pipe/shell/hvc0 overhead.
    if [ "$HILOG_STARTED" -eq 0 ] && find_ohos_pid "hilogd" >/dev/null 2>&1; then
        HILOG_STARTED=1
        echo "MACMONY_HILOGD_UP t=${ELAPSED}s hilog_serial=$HILOG_SERIAL"
        if [ "$HILOG_SERIAL" = "1" ]; then
            (
                exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true
                "$MSH" "$ROOT" /system/bin/hilog /system/bin/hilog 2>/dev/null | \
                tee /tmp/hilog.log | \
                while IFS= read -r line; do
                    case "$line" in
                        *mshvk*|*mshdisp*|*mshbuf*|*mshaudio*|*mshvideo*|*mshclip*|*mshptr*|*mshsys*|*mshgnss*|*mshcam*|*msh.wifi*|*MACMONY_VK_PROFILE*|*MACMONY_DISP_PROFILE*|*DISPLAY_RESIZED*|*vulkan*|*lavapipe*|*llvmpipe*|*render_service*|*RenderService*|*StorageDaemon*|*StorageManager*|*DiskManager*|*disk_manager*|*storage_daemon*|*SIGSEGV*|*Fault*|*C01400*|*01400*)
                            echo "[HILOG] $line"
                            ;;
                    esac
                done
            ) &
            HILOG_PID=$!
        fi
    fi

    if [ "$COMP_REPORTED" -eq 0 ]; then
        cpid="$(find_ohos_pid "composer_host" || true)"
        if [ -n "$cpid" ]; then
            COMP_REPORTED=1
            echo "MACMONY_COMPOSER_HOST_ALIVE pid=$cpid t=${ELAPSED}s"
        fi
    fi

    if [ "$RS_REPORTED" -eq 0 ]; then
        rpid="$(find_ohos_pid "render_service" || true)"
        if [ -n "$rpid" ]; then
            RS_REPORTED=1
            echo "MACMONY_RENDER_SERVICE_ALIVE pid=$rpid t=${ELAPSED}s"
        fi
    fi

    if [ "$BOOT_DONE" -eq 0 ]; then
        val="$("$MSH" "$ROOT" /system/bin/param /system/bin/param get bootevent.boot.completed 2>/dev/null | tr -d '\r\n ' || true)"
        if [ "$val" = "true" ]; then
            BOOT_DONE=1
            echo "bootevent.boot.completed=true"
            echo "MACMONY_BOOT_COMPLETED t=${ELAPSED}s"
            # Print Mesa log tail if present
            if [ -s "$ROOT/data/log/mesa.log" ]; then
                echo "=== MESA_LOG ==="
                tail -n 30 "$ROOT/data/log/mesa.log"
            fi
        fi
    fi

    # Throttle background daemons every 4s (and on heartbeat ticks) in two
    # cgroup v2 slices so background work never starves interactive UI:
    #   - bg-throttle (30% of 1 vCPU): functional data/media/cloud sync services
    #   - bg-ai-throttle (5% of 1 vCPU): NPU-less AI/ML classifiers, semantic
    #     indexers, analytics, and virtio-fs file monitors that otherwise spin
    #     continuously on CPU-only inference or unsupported fs-flag ioctls.
    if [ $((ELAPSED % 4)) -eq 0 ] || [ $((ELAPSED % 10)) -eq 0 ]; then
        BG_CNT=0
        if [ -w /sys/fs/cgroup/bg-throttle/cgroup.procs ]; then
            if [ "$BG_LIMIT_SET" -eq 0 ]; then
                echo 10 > /sys/fs/cgroup/bg-throttle/cpu.weight 2>/dev/null || true
                echo "30000 100000" > /sys/fs/cgroup/bg-throttle/cpu.max 2>/dev/null || true
                mkdir -p /sys/fs/cgroup/bg-ai-throttle 2>/dev/null || true
                if [ -w /sys/fs/cgroup/bg-ai-throttle/cpu.max ]; then
                    echo 1 > /sys/fs/cgroup/bg-ai-throttle/cpu.weight 2>/dev/null || true
                    echo "5000 100000" > /sys/fs/cgroup/bg-ai-throttle/cpu.max 2>/dev/null || true
                fi
                BG_LIMIT_SET=1
            fi
            for p in /proc/[0-9]*; do
                [ -r "$p/cmdline" ] || continue
                cmd="$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null || true)"
                case "$cmd" in
                    *render_service*|*composer_host*|*allocator_host*|*mmi_service*|*sceneboard*|*audio_host*|*codec_host*|*macmony_*)
                        continue
                        ;;
                    *index_insert_service*|*file_monitor*|*hiai*|*aidataservice*|*FusionSearch*|*fusion_search*|*search_service*|*hianalytics*|*analyticsservice*|*intelligent_voice*)
                        pid="${p#/proc/}"
                        target_cg="/sys/fs/cgroup/bg-ai-throttle/cgroup.procs"
                        [ -w "$target_cg" ] || target_cg="/sys/fs/cgroup/bg-throttle/cgroup.procs"
                        if echo "$pid" > "$target_cg" 2>/dev/null; then
                            BG_CNT=$((BG_CNT + 1))
                        fi
                        renice 15 "$pid" >/dev/null 2>&1 || true
                        ;;
                    *distributeddata*|*medialibrary*|*media_scanner*|*cloudfileservice*|*file_access_service*|*datashare*)
                        pid="${p#/proc/}"
                        if echo "$pid" > /sys/fs/cgroup/bg-throttle/cgroup.procs 2>/dev/null; then
                            BG_CNT=$((BG_CNT + 1))
                        fi
                        renice 10 "$pid" >/dev/null 2>&1 || true
                        ;;
                esac
            done
        fi
    fi

    # Periodic heartbeat every 10s with live HarmonyOS process count.
    if [ $((ELAPSED % 10)) -eq 0 ]; then
        ohos_cnt=$(grep -l "msh" /proc/[0-9]*/cmdline 2>/dev/null | wc -l || echo 0)
        echo "MACMONY_HEARTBEAT t=${ELAPSED}s procs=$ohos_cnt bg_throttled=$BG_CNT boot_done=$BOOT_DONE rs=$RS_REPORTED comp=$COMP_REPORTED"
    fi
done

# Uncap background cgroups immediately on shutdown so throttled indexers/ML
# processes cannot stall inside kernel do_exit() teardown and cause EBUSY
# when /init unmounts /mnt/rootfs.
for cg in /sys/fs/cgroup/bg-throttle /sys/fs/cgroup/bg-ai-throttle; do
    if [ -w "$cg/cpu.max" ]; then
        echo "max 100000" > "$cg/cpu.max" 2>/dev/null || true
        echo 100 > "$cg/cpu.weight" 2>/dev/null || true
    fi
done

if [ "$SHUTDOWN_REQ" -eq 1 ]; then
    echo "MACMONY_GRACEFUL_SHUTDOWN_START t=${ELAPSED}s"
    RC=0
    # Immediately stop display/compositor & UI shell in one pass (~10 ms) so
    # HarmonyOS never renders a spurious lockscreen animation during VM stop.
    ui_pids="$(grep -laE 'composer_host|render_service|sceneboard|screenlock_server' /proc/[0-9]*/cmdline 2>/dev/null | sed -n 's|^/proc/\([0-9]*\)/cmdline$|\1|p' || true)"
    [ -n "$ui_pids" ] && kill -KILL $ui_pids 2>/dev/null || true
    kill -TERM "$INIT_PID" 2>/dev/null || true
else
    RC=0
    wait "$INIT_PID" || RC=$?
    echo "MACMONY_OHOS_INIT_EXITED rc=$RC t=${ELAPSED}s"
    if [ "$RC" -eq 43 ]; then
        echo "MACMONY_GUEST_POWER_ACTION=poweroff"
        RC=0
    elif [ "$RC" -eq 42 ]; then
        echo "MACMONY_GUEST_POWER_ACTION=reboot"
        RC=0
    fi
fi

[ -n "${SLEEP_PID:-}" ] && kill "$SLEEP_PID" 2>/dev/null || true
[ -n "$HILOG_PID" ] && kill "$HILOG_PID" 2>/dev/null || true
[ -n "${SYS_SYNC_PID:-}" ] && kill "$SYS_SYNC_PID" 2>/dev/null || true
[ -n "$SIDELOADD_PID" ] && kill "$SIDELOADD_PID" 2>/dev/null || true
[ -n "$INPUTD_PID" ] && kill "$INPUTD_PID" 2>/dev/null || true
kill "$TAIL_RT_PID" "$DAEMON_PID" 2>/dev/null || true
exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true

# List every PID (excluding PID 1, this script, and this helper's own pipeline)
# holding any reference to $ROOTFS via exe, cwd, root, open fds, memory maps,
# or cmdline in a single fast pass (~20 ms, zero per-fd forks, immune to
# rewritten /proc/<pid>/cmdline and ARG_MAX).
list_rootfs_holders() {
    {
        ls -ld /proc/[0-9]*/exe /proc/[0-9]*/cwd /proc/[0-9]*/root 2>/dev/null || true
        ls -l /proc/[0-9]*/fd 2>/dev/null || true
        grep -l "$ROOTFS" /proc/[0-9]*/maps 2>/dev/null || true
        grep -laE 'msh|macmony_|/mnt/rootfs' /proc/[0-9]*/cmdline 2>/dev/null || true
    } | awk -v r="$ROOTFS" -v me="$$" '
        BEGIN {
            if ((getline s < "/proc/self/stat") > 0) {
                close("/proc/self/stat")
                sub(/^.*\)[ ]+/, "", s)
                split(s, a, " ")
                sub_pid = a[2]
            }
        }
        function is_self_tree(p,    s, a, pp) {
            if (p == "1" || p == me || p == sub_pid) return 1
            if ((getline s < ("/proc/" p "/stat")) > 0) {
                close("/proc/" p "/stat")
                sub(/^.*\)[ ]+/, "", s)
                split(s, a, " ")
                pp = a[2]
                if (pp == sub_pid) return 1
                if ((getline s < ("/proc/" pp "/stat")) > 0) {
                    close("/proc/" pp "/stat")
                    sub(/^.*\)[ ]+/, "", s)
                    split(s, a, " ")
                    if (a[2] == sub_pid) return 1
                }
            }
            return 0
        }
        /^\/proc\/[0-9]+\/fd:$/ {
            cur = $0
            sub(/^\/proc\//, "", cur)
            sub(/\/fd:$/, "", cur)
            next
        }
        /^\/proc\/[0-9]+\/(maps|cmdline)$/ {
            p = $0
            sub(/^\/proc\//, "", p)
            sub(/\/.*$/, "", p)
            if (p ~ /^[0-9]+$/ && !seen[p]++ && !is_self_tree(p)) print p
            next
        }
        / -> / {
            idx = index($0, " -> ")
            target = substr($0, idx + 4)
            if (index(target, r) != 1) next
            if ($0 ~ /\/proc\/[0-9]+\/(exe|cwd|root) -> /) {
                p = substr($0, 1, idx - 1)
                sub(/^.*\/proc\//, "", p)
                sub(/\/.*$/, "", p)
            } else {
                p = cur
            }
            if (p ~ /^[0-9]+$/ && !seen[p]++ && !is_self_tree(p)) print p
        }
    '
}

kill_rootfs_holders() {
    sig="$1"
    pids="$(list_rootfs_holders || true)"
    [ -n "$pids" ] && kill "-$sig" $pids 2>/dev/null || true
}

# Cleanly unmount any mounted external USB/FUSE volumes under $ROOT/mnt/data/
# by inspecting /proc/mounts directly (handles FUSE ENOTCONN even after daemon exit;
# FUSE overlay first, then underlying block mount) so USB volumes flush cleanly and
# /mnt/rootfs unmounts without a dirty journal.
unmount_external_volumes() {
    for sub in external_fuse external dvr voldata; do
        prefix="$ROOT/mnt/data/$sub/"
        awk -v p="$prefix" 'index($2, p) == 1 { print $2 }' /proc/mounts 2>/dev/null | \
        while IFS= read -r mp; do
            [ -n "$mp" ] || continue
            umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
        done
    done
}

# Flush & unmount external USB/FUSE filesystems before terminating FUSE daemons
unmount_external_volumes

kill_rootfs_holders TERM
sleep 0.25
for cg in /sys/fs/cgroup/bg-throttle /sys/fs/cgroup/bg-ai-throttle; do
    if [ -w "$cg/cgroup.kill" ]; then
        echo 1 > "$cg/cgroup.kill" 2>/dev/null || true
    fi
done
kill_rootfs_holders KILL
kill -KILL "$INIT_PID" "$DAEMON_PID" "${SYS_SYNC_PID:-}" "${HILOG_PID:-}" "${TAIL_RT_PID:-}" "${SLEEP_PID:-}" "${SIDELOADD_PID:-}" "${INPUTD_PID:-}" 2>/dev/null || true
# Wait for kernel task teardown so /init's umount /mnt/rootfs never races EBUSY.
rem=""
i=0
while [ "$i" -lt 30 ]; do
    rem="$(list_rootfs_holders || true)"
    [ -z "$rem" ] && break
    kill -KILL $rem 2>/dev/null || true
    usleep 50000 2>/dev/null || sleep 0.05
    i=$((i + 1))
done
if [ -n "$rem" ]; then
    echo "MACMONY_SHUTDOWN_LINGERING_HOLDERS pids=$rem"
fi
wait "$INIT_PID" 2>/dev/null || true
exec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true
if [ -n "${SHARED_BIND_DIR:-}" ]; then
    umount "$SHARED_BIND_DIR" 2>/dev/null || umount -l "$SHARED_BIND_DIR" 2>/dev/null || true
fi
unmount_external_volumes
sync
echo "MACMONY_GRACEFUL_SHUTDOWN_DONE rc=$RC"
exit "$RC"
