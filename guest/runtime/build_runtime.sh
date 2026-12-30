#!/bin/sh
# Build the freestanding static HarmonyOS runtime launcher (msh + msh.entry)
# into $OUT/runtime without writing inside the source tree.
# Runs inside the builder container.
set -eu

REPO="${1:?usage: build_runtime.sh <repo_dir> <out_dir>}"
OUT="${2:?usage: build_runtime.sh <repo_dir> <out_dir>}"

OBJ="$OUT/obj/runtime"
DEST="$OUT/runtime"
mkdir -p "$OBJ" "$DEST"

FLAGS="-target aarch64-linux-gnu -mno-outline-atomics -ffreestanding -fno-stack-protector -fno-exceptions -fno-rtti -fno-threadsafe-statics -fno-pic -fno-asynchronous-unwind-tables -mgeneral-regs-only -O2 -std=c++20 -Wall -Wno-unused -Wno-parentheses"

PIDS=""
for f in main sys filter dev arena binder net; do
    clang++ $FLAGS -c "$REPO/runtime/$f.cc" -o "$OBJ/$f.o" &
    PIDS="$PIDS $!"
done
clang -target aarch64-linux-gnu -c "$REPO/runtime/entry.S" -o "$OBJ/entry.o"

FAIL=0
for p in $PIDS; do
    wait "$p" || FAIL=1
done
[ "$FAIL" -eq 0 ]

rm -f "$DEST/msh" "$DEST/msh.entry"
ld.lld -static --image-base=0x2000000000 -z separate-code -o "$DEST/msh" \
    "$OBJ/entry.o" "$OBJ/main.o" "$OBJ/sys.o" "$OBJ/filter.o" \
    "$OBJ/dev.o" "$OBJ/arena.o" "$OBJ/binder.o" "$OBJ/net.o"

python3 - "$DEST/msh" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
at, = struct.unpack_from('<Q', d, 40)
n, = struct.unpack_from('<H', d, 60)
S = [struct.unpack_from('<IIQQQQIIQQ', d, at + 64 * i) for i in range(n)]
for s in S:
    if s[1] != 2:
        continue
    names = S[s[6]][4]
    for k in range(s[5] // 24):
        name, _, _, _, value, _ = struct.unpack_from('<IBBHQQ', d, s[4] + 24 * k)
        if d[names + name:].split(b'\0', 1)[0] == b'rt_entry':
            open(sys.argv[1] + '.entry', 'w').write(hex(value))
PY

[ -s "$DEST/msh.entry" ]
echo "[runtime] built: $(ls -lh "$DEST/msh") rt_entry=$(cat "$DEST/msh.entry")"
