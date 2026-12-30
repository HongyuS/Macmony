# MateBook Pro HarmonyOS 7 PC Firmware Provisioning

Host-side tools for downloading, verifying, and unpacking official Huawei HOTA
firmware for the **MateBook Pro (`HAD-W24`, HarmonyOS `7.0.0.105 SP10`)** into
an external data directory outside the git repository.

## Storage & Disk Budget

- **Never** unpack or store firmware archives, partition images, or extracted
  system files inside a git repository. `provision.py` refuses to write inside
  any git working tree by default.
- Set `MACMONY_DATA_DIR` (or `MACMONY_FIRMWARE_DIR` / `MACMONY_CONTAINERS_DIR`)
  to an external directory with **at least 30 GiB free**:
  - `update_full_base.zip`: ~11.14 GiB (`11,960,779,168` bytes)
  - Unpacked container rootfs (with local LLM weights skipped): ~12–13 GiB
- By default, `/sys_prod/variant/region_comm/china/ai_model/llm` (~4.7 GB) is
  skipped during EROFS extraction. Pass `--include-llm` if you explicitly need
  local LLM weights.

## How Unpacking Works

1. `native/image.cc` is compiled natively on macOS ARM64 (`clang++ -std=c++20 -O2 -DMAIN`)
   into `<firmware-dir>/.cache/image` to extract EROFS (LZ4 4 KB blocks) and ext4
   partition images without root privileges or loop mounting.
2. `provision.py` parses the ZIP64 central directory (`packageinfo.mbn` + `update.bin`)
   and the `update.bin` TLV type-5 partition table (matching `shared/src/jvmMain/kotlin/Firmware.kt`).
3. Each required partition (`system`, `chip_prod`, `sys_prod`, `vendor`, `cust`,
   `updater_ramdisk` / `updater_ramdisk_a`) is inflated in a single pass, sparse-written
   to a temporary `.image` file, verified against its official **SHA-256** digest from
   the `update.bin` manifest, unpacked into `<container>/root/` (or `<container>/recovery/`),
   and immediately deleted to keep peak disk usage low.
4. Top-level rootfs symlinks (`bin`, `lib`, `etc`, `usr`, `init`, `chipset`) and
   runtime mountpoint directories (`data`, `dev`, `log`, `mnt`, `storage`, `config`,
   `tmp`, `updater`, `eng_system`, `eng_chipset`, `module_update`) are created while
   leaving `system/lib/ld-musl-aarch64.so.1` pristine.

## Usage

```bash
# 1. Inspect the remote HOTA package manifest without downloading
./guest/firmware/provision.sh inspect matebook-7.0.0.105

# 2. Download, SHA-256 verify, unpack, configure HAD-W24 identity, and verify
MACMONY_DATA_DIR=/path/to/external/data \
  ./guest/firmware/provision.sh provision --container-name matebook-dev

# 3. Regenerate or inspect HAD-W24 kernel cmdline parameters
python3 ./guest/firmware/identity.py --container /path/to/external/data/containers/matebook-dev --json

# 4. Build a case-sensitive 20 GiB sparse ext4 rootfs image (via Linux ARM64 Docker on macOS)
#    Produces rootfs.base.ext4 (pristine) + APFS CoW clone rootfs.ext4, verifies 0 byte delta & e2fsck -fn
MACMONY_DATA_DIR=/path/to/external/data \
  ./guest/firmware/provision.sh build-ext4 \
    --zip /path/to/external/data/firmware/matebook-7.0.0.105/update_full_base.zip \
    --container-dir /path/to/external/data/containers/matebook-dev \
    --size-gib 20

# 5. Re-verify an existing container
./guest/firmware/provision.sh verify --container-dir /path/to/external/data/containers/matebook-dev

# 6. Run unit tests
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s guest/firmware -p 'test_*.py' -v
```

## Case-Sensitive ext4 Rootfs Image Layout

Default macOS APFS volumes are case-insensitive, which causes minor file collisions
when unpacking Linux/HarmonyOS EROFS partitions directly to the host filesystem.
`provision.sh build-ext4` unpacks the verified HOTA archive inside a Linux ARM64
container directly onto a loop-mounted sparse **ext4** image (`rootfs.base.ext4`),
verifies **0 byte delta** across every unpacked partition, runs `e2fsck -fn`, and
creates a copy-on-write clone (`rootfs.ext4`) for VM execution and runtime overlay staging.

Inside `rootfs.ext4` (mounted at `/mnt/rootfs` by the guest initramfs):

```text
/
├── root/            # HarmonyOS filesystem tree passed to msh (system/, vendor/, chip_prod/, sys_prod/, cust/, data/, .fake/proc/{cmdline,dsmm/dsl})
├── run/             # Writable sibling runtime directory (<root>/../run for msh arena, rt.log, kmsg, net, uevent)
├── recovery/        # Unpacked updater_ramdisk_a
├── original/        # Pristine firmware backups for runtime overlay / libc patching
├── container.json
├── identity.json
└── cmdline
```

## HAD-W24 Identity & Kernel Command Line Rules

HarmonyOS `init` reads device identity parameters from `/proc/cmdline` and
`/proc/dsmm/dsl`. Without `devmodel`, `certifiedModel`, `vendorcountry`, `oemSn`,
and `ohos.boot.sn`, HarmonyOS falls back to the generic `ohos` factory profile.

Key MateBook Pro PC parameters:

| Parameter | Source | Value |
|---|---|---|
| `devmodel` | `/proc/cmdline` | `HAD-W24` |
| `certifiedModel` | `/proc/cmdline` | `HAD-W24` |
| `vendorcountry` | `/proc/cmdline` | `hw/cn` |
| `oemSn` | `/proc/cmdline` | `DRMY<12 random chars>` |
| `ohos.boot.sn` | `/proc/cmdline` | same as `oemSn` |
| `ohos.boot.msh_zone` | `/proc/cmdline` | IANA timezone (e.g. `UTC`) |
| `const.product.devicetype` | `sys_prod/etc/param/*.para` & `.fake/proc/dsmm/dsl` | `2in1` |

### Trailing-Space Command Line Rule

OpenHarmony `init` delimits `/proc/cmdline` parameter values by the following
ASCII space (`' '`). If a HarmonyOS parameter appears at the very end of the
line immediately before `'\n'`, `init` includes the newline in the value and
discards it.

Matching `shared/src/commonMain/kotlin/Identity.kt`, `identity.py` always
terminates the command line with the non-HarmonyOS sentinel token `quiet`
followed by `'\n'`:

```text
ohos.boot.hardware=msh ohos.boot.mode=normal ohos.boot.reboot_reason=AP_S_COLDBOOT ohos.boot.root_package=true devmodel=HAD-W24 certifiedModel=HAD-W24 vendorcountry=hw/cn oemSn=DRMYXXXXXXXXXXXX ohos.boot.msh_zone=UTC ohos.boot.sn=DRMYXXXXXXXXXXXX quiet
```

Every HarmonyOS `key=value` token is guaranteed to end with a trailing space,
even when passed through a Linux kernel whose `/proc/cmdline` strips trailing
whitespace before the newline.
