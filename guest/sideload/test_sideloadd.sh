#!/bin/sh
# Build and test guest/sideload/macmony_sideloadd.c (trust JSON merging + NDJSON RPC
# protocol + 46+ paths + >128 rejection + versions >64 KiB + ping api_version/oobe_completed +
# timeout clamping + ensure_profile_dirs + orphan tmp sweep + path-traversal rejection).
# Runs natively on macOS (clang ASan+UBSan) or inside Linux containers (clang/gcc).
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

CC="${CC:-$(command -v clang || command -v gcc)}"
BIN="$TMPDIR/macmony_sideloadd"

SAN_FLAGS=""
PROBE_C="$TMPDIR/san_probe.c"
PROBE_BIN="$TMPDIR/san_probe"
printf 'int main(void) { return 0; }\n' > "$PROBE_C"
if "$CC" -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer "$PROBE_C" -o "$PROBE_BIN" 2>/dev/null; then
    SAN_FLAGS="-fsanitize=address,undefined -fno-omit-frame-pointer"
    export ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=0:abort_on_error=1}"
    export UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}"
    echo "[test_sideloadd] compiling $SCRIPT_DIR/macmony_sideloadd.c with $CC (ASan+UBSan)"
else
    if [ "$(uname -s)" = "Darwin" ]; then
        echo "[test_sideloadd] ERROR: ASan+UBSan probe failed on macOS" >&2
        exit 1
    fi
    echo "[test_sideloadd] compiling $SCRIPT_DIR/macmony_sideloadd.c with $CC (sanitizers unavailable on host libc)"
fi

# shellcheck disable=SC2086
"$CC" -O1 -g $SAN_FLAGS -Wall -Wextra -Werror "$SCRIPT_DIR/macmony_sideloadd.c" -o "$BIN"

# 1. Test --apply-trust idempotency and JSON preservation
OHOS="$TMPDIR/rootfs/root"
mkdir -p "$OHOS/system/etc/security" \
         "$OHOS/data/local/tmp" \
         "$OHOS/data/service/el1/public/profiles" \
         "$OHOS/data/service/el1/public/bms/bundle_manager_service" \
         "$OHOS/system/app/HwStartupGuide" \
         "$TMPDIR/sideload/trust" \
         "$TMPDIR/sideload/staged/job1" \
         "$TMPDIR/sideload/staged/job50"

# Plant orphan macmony-* directory + unrelated directory to verify startup sweep
mkdir -p "$OHOS/data/local/tmp/macmony-orphan-123" "$OHOS/data/local/tmp/keep-other"
printf 'stale' > "$OHOS/data/local/tmp/macmony-orphan-123/old.hap"
printf 'keep' > "$OHOS/data/local/tmp/keep-other/keep.txt"

cat > "$OHOS/system/etc/security/trusted_root_ca.json" <<'EOF'
{
    "C=CN, O=Huawei, CN=Existing": "-----BEGIN CERTIFICATE-----\nEXISTING\n-----END CERTIFICATE-----\n"
}
EOF

cat > "$OHOS/system/etc/security/trusted_apps_sources.json" <<'EOF'
{
    "version": "1.0.1",
    "trust-app-source": [
        {
            "name": "huawei app gallery",
            "root-ca": "C=CN, O=Huawei, CN=Existing",
            "max-certs-path": 3
        }
    ]
}
EOF

cat > "$TMPDIR/sideload/trust/sideload_trust.json" <<'EOF'
{
  "root_subject": "C=ZZ, O=msh, OU=Macmony, CN=Macmony Sideload Root",
  "root_pem": "-----BEGIN CERTIFICATE-----\nMACMONYTEST\n-----END CERTIFICATE-----\n",
  "source_entry": {
    "name": "macmony sideload",
    "app-signing-cert": "C=ZZ, O=msh, OU=Macmony, CN=Macmony Sideload Application",
    "profile-signing-certificate": "C=ZZ, O=msh, OU=Macmony, CN=Macmony Sideload Application",
    "profile-debug-signing-certificate": "C=ZZ, O=msh, OU=Macmony, CN=Macmony Sideload Application",
    "issuer-ca": "C=ZZ, O=msh, OU=Macmony, CN=Macmony Sideload Root",
    "root-ca": "C=ZZ, O=msh, OU=Macmony, CN=Macmony Sideload Root",
    "max-certs-path": 2,
    "critialcal-cert-extension": ["keyusage"]
  }
}
EOF

OUT1="$("$BIN" --apply-trust "$OHOS" "$TMPDIR/sideload/trust/sideload_trust.json")"
echo "$OUT1"
echo "$OUT1" | grep -q "status=applied"

OUT2="$("$BIN" --apply-trust "$OHOS" "$TMPDIR/sideload/trust/sideload_trust.json")"
echo "$OUT2"
echo "$OUT2" | grep -q "status=already_trusted"

python3 - "$OHOS/system/etc/security" <<'PY'
import json, sys
from pathlib import Path

sec = Path(sys.argv[1])
roots = json.loads((sec / "trusted_root_ca.json").read_text())
assert "C=CN, O=Huawei, CN=Existing" in roots
assert roots["C=ZZ, O=msh, OU=Macmony, CN=Macmony Sideload Root"].startswith("-----BEGIN CERTIFICATE-----")

sources = json.loads((sec / "trusted_apps_sources.json").read_text())
names = [e["name"] for e in sources["trust-app-source"]]
assert names == ["huawei app gallery", "macmony sideload"], names
print("[test_sideloadd] trust JSON verification PASS")
PY

# 2. Test full NDJSON RPC over Unix socket with a controllable stub msh harness
mkdir -p "$OHOS/data/service/el0/access_token"
cat > "$OHOS/data/service/el0/access_token/nativetoken.json" <<'EOF'
[
  {"processName": "other", "tokenId": 111111},
  {"processName": "hdcd", "tokenId": 671088999}
]
EOF

STATE_DIR="$TMPDIR/stub_state"
mkdir -p "$STATE_DIR"
printf 'true\n' > "$STATE_DIR/boot_completed"
printf 'true\n' > "$STATE_DIR/bms_ready"
printf '26\n' > "$STATE_DIR/api_version"
printf 'true\n' > "$STATE_DIR/if_startup_ready"
printf '0\n' > "$STATE_DIR/device_provisioned"
printf '0\n' > "$STATE_DIR/user_setup_complete"
printf 'ok\n' > "$STATE_DIR/install_mode"

cat > "$TMPDIR/stub_msh" <<EOF
#!/bin/sh
STATE_DIR="$STATE_DIR"
root="\$1"; tool="\$2"; shift 3
case "\$root" in
    T671088999:*) ohos_root="\${root#T671088999:}" ;;
    *) echo "missing hdcd token prefix: \$root" >&2; exit 1 ;;
esac
case "\$tool" in
    /system/bin/param)
        key="\$2"
        case "\$key" in
            bootevent.boot.completed) cat "\$STATE_DIR/boot_completed" ;;
            bootevent.bms.main.bundles.ready) cat "\$STATE_DIR/bms_ready" ;;
            const.ohos.apiversion) cat "\$STATE_DIR/api_version" ;;
            persist.sys.abilityms.if_startup_ready) cat "\$STATE_DIR/if_startup_ready" ;;
            *) echo "" ;;
        esac
        ;;
    /system/bin/sqlite3)
        sql="\$3"
        case "\$sql" in
            *device_provisioned*) cat "\$STATE_DIR/device_provisioned" ;;
            *user_setup_complete*) cat "\$STATE_DIR/user_setup_complete" ;;
            *) echo "0" ;;
        esac
        ;;
    /system/bin/bm)
        sub="\$1"
        case "\$sub" in
            install)
                # Record profile directory state and target path count for assertions
                if [ -d "\$ohos_root/data/service/el1/public/profiles/debug" ] && [ -d "\$ohos_root/data/service/el1/public/profiles/release" ]; then
                    printf 'ok\n' > "\$STATE_DIR/profiles_ready"
                fi
                target=""
                while [ \$# -gt 0 ]; do
                    if [ "\$1" = "-p" ]; then
                        target="\$2"
                        shift 2
                        continue
                    fi
                    shift
                done
                host_target="\$ohos_root\$target"
                if [ -d "\$host_target" ]; then
                    ls -1 "\$host_target" | wc -l | tr -d ' ' > "\$STATE_DIR/last_install_file_count"
                elif [ -f "\$host_target" ]; then
                    printf '1\n' > "\$STATE_DIR/last_install_file_count"
                fi
                mode="\$(cat "\$STATE_DIR/install_mode")"
                case "\$mode" in
                    ok)
                        echo "install bundle successfully."
                        ;;
                    conflict)
                        echo "error: failed to install bundle. code:9568332 error: install sign info inconsistent."
                        exit 1
                        ;;
                    untrusted)
                        echo "error: failed to install bundle. code:9568258 signature not trusted."
                        exit 1
                        ;;
                    sleep3)
                        sleep 3
                        echo "install bundle successfully."
                        ;;
                esac
                ;;
            dump)
                if [ "\$2" = "-a" ]; then
                    printf 'cn.wps.mobileoffice.hap\n'
                    printf 'dev.macmony.sample\n'
                    printf 'com.ignored.system\n'
                else
                    bundle="\$3"
                    python3 - "\$bundle" <<'PYDUMP'
import json, sys
b = sys.argv[1]
if b == "cn.wps.mobileoffice.hap":
    # Emit >100 KiB JSON with nested dependency versionCode decoy BEFORE top-level versionCode
    mods = []
    for i in range(46):
        mods.append({
            "moduleName": f"hsp_module_{i:02d}",
            "dependencies": [{"bundleName": "com.decoy.dep", "versionCode": 99999}],
            "padding": "X" * 2048,
        })
    obj = {
        "bundleName": b,
        "hapModuleInfos": mods,
        "mainAbility": "WpsMainAbility",
        "versionCode": 1001201,
        "versionName": "1.12.1",
    }
    print(f"{b}:")
    print(json.dumps(obj))
elif b == "dev.macmony.sample":
    obj = {
        "bundleName": b,
        "mainAbility": "EntryAbility",
        "applicationInfo": {
            "versionCode": 42,
            "versionName": "1.0.42",
        },
    }
    print(f"{b}:")
    print(json.dumps(obj))
else:
    obj = {
        "bundleName": b,
        "versionCode": 7,
        "versionName": "0.0.7",
    }
    print(f"{b}:")
    print(json.dumps(obj))
PYDUMP
                fi
                ;;
            uninstall)
                echo "uninstall bundle successfully."
                ;;
        esac
        ;;
    /system/bin/aa)
        echo "start ability successfully."
        ;;
esac
EOF
chmod +x "$TMPDIR/stub_msh"

printf 'FAKEHAPDATA' > "$TMPDIR/sideload/staged/job1/0-demo.hap"
i=0
while [ "$i" -lt 50 ]; do
    printf 'MOD%d' "$i" > "$TMPDIR/sideload/staged/job50/mod_${i}.hsp"
    i=$((i + 1))
done

# Restrict profiles dir to 0555 to verify ensure_profile_dirs repairs it before bm install
chmod 0555 "$OHOS/data/service/el1/public/profiles"

python3 - "$BIN" "$TMPDIR" "$OHOS" "$STATE_DIR" <<'PY'
import json, os, shutil, socket, stat, subprocess, sys, time
from pathlib import Path

bin_path, tmp, ohos_str, state_str = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
ohos = Path(ohos_str)
state = Path(state_str)
sock_path = os.path.join(tmp, "sideload.sock")

srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(1)

proc = subprocess.Popen(
    [
        bin_path,
        os.path.join(tmp, "rootfs"),
        "--sideload-dir", os.path.join(tmp, "sideload"),
        "--msh", os.path.join(tmp, "stub_msh"),
        "--unix-sock", sock_path,
        "--once",
    ],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)

conn, _ = srv.accept()
rf = conn.makefile("r", encoding="utf-8")
wf = conn.makefile("w", encoding="utf-8")

ready = json.loads(rf.readline())
assert ready["type"] == "ready" and ready["trust_applied"] is True, ready

# 2a. Verify startup sweep deleted orphan macmony-* dir while preserving unrelated dirs
assert not (ohos / "data/local/tmp/macmony-orphan-123").exists(), "orphan macmony-* dir was not swept"
assert (ohos / "data/local/tmp/keep-other/keep.txt").read_text() == "keep"
print("[test_sideloadd] orphan tmp sweep PASS")

def rpc(obj):
    wf.write(json.dumps(obj) + "\n")
    wf.flush()
    while True:
        msg = json.loads(rf.readline())
        if msg["type"] == "result":
            return msg

# 2b. Verify ping api_version + ALL oobe_completed detection paths
bui = ohos / "data/service/el1/public/bms/bundle_manager_service/bundle_user_info.json"
bui.write_text("", encoding="utf-8")

# Case 1: boot_completed=false -> oobe_completed=false
(state / "boot_completed").write_text("false\n")
(state / "if_startup_ready").write_text("true\n")
r = rpc({"id": "p1", "op": "ping"})
assert r["ok"] and not r["boot_completed"] and r["api_version"] == 26 and r["oobe_completed"] is False, r

# Case 2: boot_completed=true, if_startup_ready=false -> oobe_completed=false (veto)
(state / "boot_completed").write_text("true\n")
(state / "if_startup_ready").write_text("false\n")
r = rpc({"id": "p2", "op": "ping"})
assert r["ok"] and r["boot_completed"] and r["bms_ready"] and r["api_version"] == 26 and r["oobe_completed"] is False, r

# Case 3: boot_completed=true, if_startup_ready=true, HwStartupGuide present, empty bui, db=0 -> false
(state / "if_startup_ready").write_text("true\n")
r = rpc({"id": "p3", "op": "ping"})
assert r["ok"] and r["oobe_completed"] is False, r

# Case 4: fast path via bundle_user_info.json disabledAbilities -> true
bui.write_text(json.dumps({
    "com.huawei.hmos.hwstartupguide_100": {
        "disabledAbilities": ["com.huawei.hmos.hwstartupguide.MainAbility"]
    }
}), encoding="utf-8")
r = rpc({"id": "p4", "op": "ping"})
assert r["ok"] and r["oobe_completed"] is True, r

# Case 5: DB fallback (bui empty, sqlite3 returns 1 for both) -> true
bui.write_text("", encoding="utf-8")
(state / "device_provisioned").write_text("1\n")
(state / "user_setup_complete").write_text("1\n")
r = rpc({"id": "p5", "op": "ping"})
assert r["ok"] and r["oobe_completed"] is True, r

# Case 6: DB partial (only 1 of 2 set) -> false
(state / "user_setup_complete").write_text("0\n")
r = rpc({"id": "p6", "op": "ping"})
assert r["ok"] and r["oobe_completed"] is False, r

# Case 7: Non-OOBE rootfs (HwStartupGuide removed) -> true
shutil.rmtree(ohos / "system/app/HwStartupGuide")
r = rpc({"id": "p7", "op": "ping"})
assert r["ok"] and r["oobe_completed"] is True, r
print("[test_sideloadd] ping api_version + oobe_completed matrix PASS")

# 2c. Reject path traversal
bad = rpc({"id": "2", "op": "install", "paths": ["../escape.hap"], "bundle": "dev.macmony.sample"})
assert not bad["ok"] and "invalid staged path" in bad["error"], bad

# 2d. Reject > 128 paths explicitly (never silent truncation)
too_many = rpc({
    "id": "2b",
    "op": "install",
    "paths": [f"staged/job50/mod_{i % 50}.hsp" for i in range(129)],
    "bundle": "cn.wps.mobileoffice.hap",
})
assert not too_many["ok"] and "too many staged paths" in too_many["error"], too_many
print("[test_sideloadd] >128 paths overflow rejection PASS")

# 2e. Full install + ensure_profile_dirs + dump + launch (1 file)
ok = rpc({
    "id": "3",
    "op": "install",
    "paths": ["staged/job1/0-demo.hap"],
    "replace": True,
    "bundle": "dev.macmony.sample",
    "launch": True,
    "timeout_sec": 9999,
})
assert ok["ok"] and ok["installed"] and ok["verified"] and ok["launched"], ok
assert ok["ability"] == "EntryAbility", ok
assert (state / "profiles_ready").read_text().strip() == "ok"
prof_mode = stat.S_IMODE((ohos / "data/service/el1/public/profiles").stat().st_mode)
assert (prof_mode & 0o700) == 0o700, oct(prof_mode)
print("[test_sideloadd] single install + ensure_profile_dirs PASS")

# 2f. 50-file multi-HSP install (>32 old cap!) + >64 KiB dump verification
ok50 = rpc({
    "id": "3b",
    "op": "install",
    "paths": [f"staged/job50/mod_{i}.hsp" for i in range(50)],
    "replace": True,
    "bundle": "cn.wps.mobileoffice.hap",
    "launch": False,
})
assert ok50["ok"] and ok50["installed"] and ok50["verified"], ok50
assert ok50["ability"] == "WpsMainAbility", ok50
assert (state / "last_install_file_count").read_text().strip() == "50"
print("[test_sideloadd] 50-file multi-HSP install + >64KiB dump PASS")

# 2g. Signature conflict (9568332) vs signature untrusted (9568258)
(state / "install_mode").write_text("conflict\n")
conf = rpc({
    "id": "3c",
    "op": "install",
    "paths": ["staged/job1/0-demo.hap"],
    "bundle": "dev.macmony.sample",
})
assert not conf["ok"] and conf["signature_conflict"] is True and conf["signature_untrusted"] is False, conf

(state / "install_mode").write_text("untrusted\n")
untr = rpc({
    "id": "3d",
    "op": "install",
    "paths": ["staged/job1/0-demo.hap"],
    "bundle": "dev.macmony.sample",
})
assert not untr["ok"] and untr["signature_conflict"] is False and untr["signature_untrusted"] is True, untr
print("[test_sideloadd] signature_conflict vs signature_untrusted PASS")

# 2h. Timeout clamping (1s and negative clamped to 1s fire rc=124 on 3s stub)
(state / "install_mode").write_text("sleep3\n")
t0 = time.monotonic()
to1 = rpc({
    "id": "3e",
    "op": "install",
    "paths": ["staged/job1/0-demo.hap"],
    "bundle": "dev.macmony.sample",
    "timeout_sec": 1,
})
dt1 = time.monotonic() - t0
assert not to1["ok"] and "rc=124" in to1["error"] and dt1 < 2.5, (to1, dt1)

t0 = time.monotonic()
to_neg = rpc({
    "id": "3f",
    "op": "install",
    "paths": ["staged/job1/0-demo.hap"],
    "bundle": "dev.macmony.sample",
    "timeout_sec": -10,
})
dt2 = time.monotonic() - t0
assert not to_neg["ok"] and "rc=124" in to_neg["error"] and dt2 < 2.5, (to_neg, dt2)
(state / "install_mode").write_text("ok\n")
print("[test_sideloadd] timeout_sec clamping PASS")

# 2i. op: "versions" with >64 KiB WPS dump, decoy nested versionCode, and bundles filter
vers = rpc({
    "id": "4v",
    "op": "versions",
    "bundles": ["cn.wps.mobileoffice.hap", "dev.macmony.sample", "com.not.installed"],
})
assert vers["ok"], vers
assert vers["installed"] == {
    "cn.wps.mobileoffice.hap": {"version_code": 1001201, "version_name": "1.12.1"},
    "dev.macmony.sample": {"version_code": 42, "version_name": "1.0.42"},
}, vers

vers_all = rpc({"id": "4v2", "op": "versions"})
assert vers_all["ok"] and "com.ignored.system" in vers_all["installed"], vers_all
assert vers_all["installed"]["com.ignored.system"] == {"version_code": 7, "version_name": "0.0.7"}, vers_all
print("[test_sideloadd] op: versions (>64KiB + filter) PASS")

# 2j. list & uninstall
lst = rpc({"id": "4", "op": "list"})
assert lst["ok"] and lst["bundles"] == ["cn.wps.mobileoffice.hap", "dev.macmony.sample", "com.ignored.system"], lst

uni = rpc({"id": "5", "op": "uninstall", "bundle": "dev.macmony.sample"})
assert uni["ok"], uni

wf.close()
rf.close()
conn.close()
srv.close()
out, err = proc.communicate(timeout=10)
assert proc.returncode == 0, f"rc={proc.returncode} err={err}"
assert "SIDELOAD_INSTALL=PASS" in out and "SIDELOAD_DUMP=PASS" in out and "SIDELOAD_LAUNCH=PASS" in out, out
print("[test_sideloadd] ALL RPC round-trip verifications PASS")
PY
