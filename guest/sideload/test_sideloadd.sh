#!/bin/sh
# Build and test guest/sideload/macmony_sideloadd.c (trust JSON merging + NDJSON RPC
# protocol + path-traversal rejection) without needing a running VM.
# Works inside Alpine/Linux containers (clang or gcc + python3).
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

CC="${CC:-$(command -v clang || command -v gcc)}"
BIN="$TMPDIR/macmony_sideloadd"

echo "[test_sideloadd] compiling $SCRIPT_DIR/macmony_sideloadd.c with $CC"
"$CC" -O2 -Wall -Wextra -Werror "$SCRIPT_DIR/macmony_sideloadd.c" -o "$BIN"

# 1. Test --apply-trust idempotency and JSON preservation
OHOS="$TMPDIR/rootfs/root"
mkdir -p "$OHOS/system/etc/security" "$OHOS/data/local/tmp" "$TMPDIR/sideload/trust" "$TMPDIR/sideload/staged/job1"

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

# 2. Test full NDJSON RPC over Unix socket with a stub msh harness (verifying hdcd AccessToken prefix)
mkdir -p "$OHOS/data/service/el0/access_token"
cat > "$OHOS/data/service/el0/access_token/nativetoken.json" <<'EOF'
[
  {"processName": "other", "tokenId": 111111},
  {"processName": "hdcd", "tokenId": 671088999}
]
EOF

cat > "$TMPDIR/stub_msh" <<'EOF'
#!/bin/sh
root="$1"; tool="$2"; shift 3
case "$root" in
    T671088999:*) ;;
    *) echo "missing hdcd token prefix: $root" >&2; exit 1 ;;
esac
case "$tool" in
    /system/bin/param)
        echo "true"
        ;;
    /system/bin/bm)
        sub="$1"
        case "$sub" in
            install)
                echo "install bundle successfully."
                ;;
            dump)
                if [ "$2" = "-a" ]; then
                    echo "dev.macmony.sample"
                else
                    echo '{"bundleName":"dev.macmony.sample","mainAbility":"EntryAbility"}'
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

python3 - "$BIN" "$TMPDIR" <<'PY'
import json, os, socket, subprocess, sys, time

bin_path, tmp = sys.argv[1], sys.argv[2]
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

def rpc(obj):
    wf.write(json.dumps(obj) + "\n")
    wf.flush()
    while True:
        msg = json.loads(rf.readline())
        if msg["type"] == "result":
            return msg

r = rpc({"id": "1", "op": "ping"})
assert r["ok"] and r["boot_completed"] and r["bms_ready"], r

# Reject path traversal
bad = rpc({"id": "2", "op": "install", "paths": ["../escape.hap"], "bundle": "dev.macmony.sample"})
assert not bad["ok"] and "invalid staged path" in bad["error"], bad

# Full install + dump + launch
ok = rpc({
    "id": "3",
    "op": "install",
    "paths": ["staged/job1/0-demo.hap"],
    "replace": True,
    "bundle": "dev.macmony.sample",
    "launch": True,
})
assert ok["ok"] and ok["installed"] and ok["verified"] and ok["launched"], ok
assert ok["ability"] == "EntryAbility", ok

lst = rpc({"id": "4", "op": "list"})
assert lst["ok"] and lst["bundles"] == ["dev.macmony.sample"], lst

uni = rpc({"id": "5", "op": "uninstall", "bundle": "dev.macmony.sample"})
assert uni["ok"], uni

wf.close()
rf.close()
conn.close()
srv.close()
out, err = proc.communicate(timeout=10)
assert proc.returncode == 0, f"rc={proc.returncode} err={err}"
assert "SIDELOAD_INSTALL=PASS" in out and "SIDELOAD_DUMP=PASS" in out and "SIDELOAD_LAUNCH=PASS" in out, out
print("[test_sideloadd] RPC round-trip verification PASS")
PY
