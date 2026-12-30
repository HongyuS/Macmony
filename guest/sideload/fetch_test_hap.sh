#!/bin/sh
# Download and verify a real open-source HarmonyOS PC (2in1) `.hap` fixture
# (HiSH — harmoninux/HiSH) into an external directory outside the git repo.
#
# Usage:
#   sh guest/sideload/fetch_test_hap.sh <output_dir>
set -eu

OUT_DIR="${1:?usage: fetch_test_hap.sh <output_dir>}"
mkdir -p "$OUT_DIR"

TAG="release-20260516"
URL="https://github.com/harmoninux/HiSH/releases/download/${TAG}/entry-default-20260516.zip"
ZIP_PATH="${OUT_DIR}/hish-${TAG}.zip"
HAP_PATH="${OUT_DIR}/entry-default-unsigned.hap"

if [ ! -f "$HAP_PATH" ]; then
    echo "[fetch_test_hap] downloading ${URL}"
    curl -fL --retry 3 -o "$ZIP_PATH" "$URL"
    unzip -o "$ZIP_PATH" -d "$OUT_DIR" >/dev/null
fi

[ -f "$HAP_PATH" ] || { echo "[fetch_test_hap] error: expected $HAP_PATH" >&2; exit 1; }

python3 - "$HAP_PATH" <<'PY'
import hashlib, json, sys, zipfile
from pathlib import Path

hap = Path(sys.argv[1])
h = hashlib.sha256()
with hap.open("rb") as f:
    for chunk in iter(lambda: f.read(1 << 20), b""):
        h.update(chunk)
with zipfile.ZipFile(hap) as z:
    mod = json.loads(z.read("module.json").decode("utf-8"))
app = mod["app"]
m = mod["module"]
assert "2in1" in m.get("deviceTypes", []), f"missing 2in1 deviceType: {m.get('deviceTypes')}"
print(f"HAP_FIXTURE_READY path={hap} bundle={app['bundleName']} ability={m.get('mainElement','EntryAbility')} size={hap.stat().st_size} sha256={h.hexdigest()}")
PY
