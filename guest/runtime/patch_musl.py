#!/usr/bin/env python3
"""HarmonyOS musl syscall patcher and config amenders for guest rootfs staging.

Stdlib-only Python implementation of binary musl syscall patching and rootfs
configuration transformations:
  - patch_musl(): rewrites intercepted `svc #0` sites in ld-musl-aarch64.so.1
    into branches to a companion `.stubs` page targeting `rt_entry`.
  - restore_pristine(): reverses patch_musl() back to the firmware's original bytes.
  - amend_audio_policy(): strips unsupported FAST/LOWPOWER/VOIP audio pipes.
  - amend_resource_schedule(): drops bare hdf_devhost entries without args.
  - amend_init_msh_cfg(): synchronizes hdf_devhost host IDs from firmware's
    chip_prod/etc/init/hdf_devhost.cfg and injects guest runtime env exports.
"""

from __future__ import annotations

import argparse
import json
import re
import struct
import sys
from pathlib import Path
from typing import Iterable


ELF_MAGIC = 0x464C457F
SVC0_INSN = 0xD4000001


def _u32(val: int) -> int:
    return val & 0xFFFFFFFF


def _jump(op: int, delta: int) -> int:
    return _u32(op | ((delta >> 2) & 0x03FFFFFF))


def parse_calls_header(calls_text: str) -> set[int]:
    return {int(m.group(1)) for m in re.finditer(r"X\((\d+)\)", calls_text)}


def restore_pristine(data: bytes) -> bytes:
    """Undo any prior branch patches targeting stubs beyond the ELF load end."""
    buf = bytearray(data)
    if len(buf) < 64 or struct.unpack_from("<I", buf, 0)[0] != ELF_MAGIC:
        raise ValueError("not an ELF binary")
    phoff = struct.unpack_from("<Q", buf, 32)[0]
    phnum = struct.unpack_from("<H", buf, 56)[0]
    loads = []
    for idx in range(phnum):
        p = phoff + 56 * idx
        p_type, p_flags, p_off, p_va, _p_pa, p_fsz, p_msz = struct.unpack_from("<IIQQQQQ", buf, p)
        if p_type == 1:
            loads.append((p_flags, p_off, p_va, p_fsz, p_msz))
    if not loads:
        raise ValueError("ELF has no PT_LOAD segments")
    end = (max(va + msz for _, _, va, _, msz in loads) + 4095) & ~4095
    for p_flags, p_off, p_va, p_fsz, _ in loads:
        if (p_flags & 1) == 0:
            continue
        for i in range(p_fsz // 4):
            pos = p_off + 4 * i
            x = struct.unpack_from("<I", buf, pos)[0]
            if (x & 0xFC000000) == 0x14000000:
                imm26 = x & 0x03FFFFFF
                if imm26 & 0x02000000:
                    imm26 -= 0x04000000
                if p_va + 4 * i + imm26 * 4 >= end:
                    struct.pack_into("<I", buf, pos, SVC0_INSN)
    return bytes(buf)


def patch_musl(data: bytes, entry: int, ours: set[int]) -> tuple[bytes, bytes, int]:
    """Patch ld-musl-aarch64.so.1 syscall sites and produce companion `.stubs`."""
    buf = bytearray(data)
    if len(buf) < 64 or struct.unpack_from("<I", buf, 0)[0] != ELF_MAGIC:
        raise ValueError("not an ELF binary")
    phoff = struct.unpack_from("<Q", buf, 32)[0]
    phnum = struct.unpack_from("<H", buf, 56)[0]
    loads = []
    for idx in range(phnum):
        p = phoff + 56 * idx
        p_type, p_flags, p_off, p_va, _p_pa, p_fsz, p_msz = struct.unpack_from("<IIQQQQQ", buf, p)
        if p_type == 1:
            loads.append((p_flags, p_off, p_va, p_fsz, p_msz))
    if not loads:
        raise ValueError("ELF has no PT_LOAD segments")
    end = (max(va + msz for _, _, va, _, msz in loads) + 4095) & ~4095

    stubs = bytearray()

    def emit(*words: int) -> None:
        for w in words:
            stubs.extend(struct.pack("<I", _u32(w)))

    stubs.extend(struct.pack("<Q", entry))
    # Shared trampoline at stub offset +8:
    #   stp x16, x17, [sp, #-16]!
    #   ldr x16, [pc, #-12]   (loads 8-byte rt_entry at offset 0)
    #   br  x16
    #   nop
    emit(0xA9BF47F0, 0x58000010 | ((-3 & 0x7FFFF) << 5), 0xD61F0200, 0xD503201F)

    patched_sites = 0
    for p_flags, p_off, p_va, p_fsz, _ in loads:
        if (p_flags & 1) == 0:
            continue
        for i in range(p_fsz // 4):
            pos = p_off + 4 * i
            if struct.unpack_from("<I", buf, pos)[0] != SVC0_INSN:
                continue
            nr = -1
            for k in range(1, 24):
                if i < k:
                    break
                y = struct.unpack_from("<I", buf, p_off + 4 * (i - k))[0]
                m = y & 0xFFE0001F
                if m == 0xD2800008 or m == 0x52800008:
                    nr = (y >> 5) & 0xFFFF
                    break
                if (y & 31) == 8 and ((y >> 24) & 0x7F) in (0x2A, 0x11, 0x0B):
                    break

            a = len(stubs)
            site = p_va + 4 * i
            st = end + a

            # Clone(220) special-case: strip CLONE_NEW* namespace flags on unprivileged clone
            if nr == 220 and i >= 5 and struct.unpack_from("<I", buf, p_off + 4 * (i - 5))[0] == 0xD3407C40:
                emit(
                    0x52800000 | 16,
                    0x72A00000 | (0x7E02 << 5) | 16,
                    0x8A300000,
                    SVC0_INSN,
                    _jump(0x14000000, site + 4 - (st + 16)),
                    0xD503201F,
                )
                struct.pack_into("<I", buf, pos, _jump(0x14000000, st - site))
                patched_sites += 1
                continue

            if nr >= 0 and nr not in ours:
                continue

            emit(
                0xA9BF7BFD,
                _jump(0x94000000, 8 - (a + 4)),
                0xA8C17BFD,
                _jump(0x14000000, site + 4 - (st + 12)),
            )
            struct.pack_into("<I", buf, pos, _jump(0x14000000, st - site))
            patched_sites += 1

    return bytes(buf), bytes(stubs), patched_sites


def amend_audio_policy(text: str) -> str:
    m = re.search(r'<adapter name="primary".*?</adapter>', text, flags=re.DOTALL)
    if not m:
        return text
    block = m.group(0)
    gone = [
        pm.group(1)
        for pm in re.finditer(r'<pipe name="(\w+)".*?</pipe>', block, flags=re.DOTALL)
        if re.search(r"FLAG_(FAST|LOWPOWER|VOIP)", pm.group(0))
    ]
    for name in gone:
        block = re.sub(rf'\s*<pipe name="{re.escape(name)}".*?</pipe>', "", block, flags=re.DOTALL)

    def filter_pipes(match: re.Match[str]) -> str:
        kept = [x for x in match.group(1).split(",") if x.strip() not in gone]
        return f'supportPipes="{",".join(kept)}"'

    block = re.sub(r'supportPipes="([^"]*)"', filter_pipes, block)
    return text[: m.start()] + block + text[m.end() :]


def amend_resource_schedule(text: str) -> str:
    try:
        doc = json.loads(text)
    except json.JSONDecodeError:
        return text
    services = doc.get("services")
    if not isinstance(services, list):
        return text
    kept = [
        svc
        for svc in services
        if not (
            isinstance(svc, dict)
            and isinstance(svc.get("path"), list)
            and len(svc["path"]) == 1
            and isinstance(svc["path"][0], str)
            and svc["path"][0].endswith("/hdf_devhost")
        )
    ]
    if len(kept) == len(services):
        return text
    doc["services"] = kept
    return json.dumps(doc, indent=1) + "\n"


def _collect_fw_devhosts(theirs_text: str | None, rootfs_dir: Path | None) -> dict[str, dict]:
    if not theirs_text or not theirs_text.strip():
        return {}
    try:
        fw_doc = json.loads(theirs_text)
    except json.JSONDecodeError:
        return {}
    if not isinstance(fw_doc, dict):
        return {}

    fw_by_name: dict[str, dict] = {}

    def collect_services(doc_obj: dict) -> None:
        services = doc_obj.get("services")
        if not isinstance(services, list):
            return
        for s in services:
            if isinstance(s, dict) and isinstance(s.get("name"), str):
                fw_by_name[s["name"]] = s

    collect_services(fw_doc)

    imports = fw_doc.get("import")
    if rootfs_dir is not None and isinstance(imports, list):
        root_real = rootfs_dir.resolve()
        for imp in imports:
            if not isinstance(imp, str) or not imp or ".." in imp:
                continue
            rel = imp.lstrip("/")
            if not rel:
                continue
            cand = rootfs_dir / rel
            if not cand.is_file():
                continue
            try:
                cand_real = cand.resolve()
                cand_real.relative_to(root_real)
            except (OSError, ValueError):
                continue
            try:
                imp_doc = json.loads(cand_real.read_text(encoding="utf-8"))
            except (OSError, UnicodeDecodeError, json.JSONDecodeError):
                continue
            if isinstance(imp_doc, dict):
                collect_services(imp_doc)

    return fw_by_name


def amend_init_msh_cfg(
    theirs_text: str | None,
    ours_text: str,
    extra_pre_init_exports: Iterable[tuple[str, str]] = (),
    rootfs_dir: Path | None = None,
) -> str:
    doc = json.loads(ours_text)
    fw_by_name = _collect_fw_devhosts(theirs_text, rootfs_dir)
    if fw_by_name:
        updated = []
        for s in doc.get("services", []):
            path = s.get("path") if isinstance(s, dict) else None
            is_devhost = (
                isinstance(path, list)
                and len(path) > 0
                and isinstance(path[0], str)
                and path[0].endswith("/hdf_devhost")
            )
            if is_devhost:
                name = s.get("name")
                fw = fw_by_name.get(name) if isinstance(name, str) else None
                if not fw:
                    # Omit hdf_devhost services absent from this firmware so stale
                    # host IDs never collide with another firmware host.
                    continue
                s = dict(s)
                if isinstance(fw.get("path"), list):
                    s["path"] = fw["path"][:5]
            updated.append(s)
        for extra_host in ("usb_host", "codec_host"):
            if extra_host in fw_by_name and not any(
                isinstance(s, dict) and s.get("name") == extra_host for s in updated
            ):
                extra = dict(fw_by_name[extra_host])
                ep = extra.get("path")
                if (
                    isinstance(ep, list)
                    and len(ep) > 5
                    and isinstance(ep[0], str)
                    and ep[0].endswith("/hdf_devhost")
                ):
                    extra["path"] = ep[:5]
                updated.append(extra)
        doc["services"] = updated
    if not any(isinstance(s, dict) and s.get("name") == "codec_host" for s in doc.get("services", [])):
        doc.setdefault("services", []).append(
            {
                "name": "codec_host",
                "path": ["/vendor/bin/hdf_devhost", "-i", "24", "-n", "codec_host"],
                "uid": "codec_host",
                "gid": ["codec_host", "vcodec", "dev_dma_heap", "graphics"],
                "secon": "u:r:codec_host:s0",
            }
        )

    # Register macmony_clipd as a HarmonyOS system service so init allocates an
    # AccessToken with READ_PASTEBOARD / SECURE_PASTE for bidirectional clipboard sync.
    services = list(doc.get("services", []))
    if not any(isinstance(s, dict) and s.get("name") == "macmony_clipd" for s in services):
        services.append(
            {
                "name": "macmony_clipd",
                "path": ["/vendor/bin/macmony_clipd"],
                "uid": "root",
                "gid": ["root", "system"],
                "secon": "u:r:init:s0",
                "start-mode": "condition",
                "apl": "system_basic",
                "permission": [
                    "ohos.permission.READ_PASTEBOARD",
                    "ohos.permission.SECURE_PASTE",
                ],
                "permission_acls": [
                    "ohos.permission.READ_PASTEBOARD",
                    "ohos.permission.SECURE_PASTE",
                ],
            }
        )
    # Register macmony_pointerd so init starts it early (covering OOBE, lock screen,
    # and desktop) with native MMI pointer injection and cursor management permissions.
    if not any(isinstance(s, dict) and s.get("name") == "macmony_pointerd" for s in services):
        services.append(
            {
                "name": "macmony_pointerd",
                "path": ["/vendor/bin/macmony_pointerd"],
                "uid": "root",
                "gid": ["root", "system"],
                "secon": "u:r:init:s0",
                "apl": "system_basic",
                "permission": [
                    "ohos.permission.INJECT_INPUT_EVENT",
                    "ohos.permission.MANAGE_MOUSE_CURSOR",
                    "ohos.permission.INPUT_DEVICE_CONFIGURATOR",
                    "ohos.permission.INPUT_DEVICE_CONTROLLER",
                    "ohos.permission.CONTROL_DEVICE",
                ],
                "permission_acls": [
                    "ohos.permission.INJECT_INPUT_EVENT",
                    "ohos.permission.MANAGE_MOUSE_CURSOR",
                    "ohos.permission.INPUT_DEVICE_CONFIGURATOR",
                    "ohos.permission.INPUT_DEVICE_CONTROLLER",
                    "ohos.permission.CONTROL_DEVICE",
                ],
            }
        )
    # Register macmony_sysd (AF_VSOCK port 5005) for host-to-guest battery,
    # adaptive Wi-Fi/Ethernet, timezone, dark mode, and on-demand GNSS sync.
    if not any(isinstance(s, dict) and s.get("name") == "macmony_sysd" for s in services):
        services.append(
            {
                "name": "macmony_sysd",
                "path": ["/vendor/bin/macmony_sysd"],
                "uid": "root",
                "gid": ["root", "system"],
                "secon": "u:r:init:s0",
                "apl": "system_basic",
                "permission": [
                    "ohos.permission.SET_TIME_ZONE",
                    "ohos.permission.SET_TIME",
                    "ohos.permission.UPDATE_CONFIGURATION",
                    "ohos.permission.GET_WIFI_INFO",
                    "ohos.permission.SET_WIFI_INFO",
                    "ohos.permission.SET_WIFI_CONFIG",
                    "ohos.permission.GET_WIFI_CONFIG",
                    "ohos.permission.MANAGE_WIFI_CONNECTION",
                ],
                "permission_acls": [
                    "ohos.permission.SET_TIME_ZONE",
                    "ohos.permission.SET_TIME",
                    "ohos.permission.UPDATE_CONFIGURATION",
                    "ohos.permission.GET_WIFI_INFO",
                    "ohos.permission.SET_WIFI_INFO",
                    "ohos.permission.SET_WIFI_CONFIG",
                    "ohos.permission.GET_WIFI_CONFIG",
                    "ohos.permission.MANAGE_WIFI_CONNECTION",
                ],
            }
        )
    doc["services"] = services

    for job in doc.get("jobs", []):
        if job.get("name") == "param:bootevent.boot.completed=true":
            cmds = list(job.get("cmds", []))
            if "start macmony_clipd" not in cmds:
                cmds.append("start macmony_clipd")
            job["cmds"] = cmds
            break

    exports = list(extra_pre_init_exports)
    if exports:
        for job in doc.get("jobs", []):
            if job.get("name") == "pre-init":
                cmds = list(job.get("cmds", []))
                for key, val in exports:
                    prefix = f"export {key} "
                    cmds = [c for c in cmds if not c.startswith(prefix)]
                    cmds.append(f"export {key} {val}")
                job["cmds"] = cmds
                break
    return json.dumps(doc, indent=1) + "\n"


def amend_hgm_policy(text: str) -> str:
    """Unlock native high refresh rate (up to host display mode Hz) for Auto mode (-1)
    and desktop window interactions in hgm_policy_config.xml.
    HarmonyOS HGM clamps active refresh rate to GetDisplaySupportedModes(), so 60 Hz
    displays remain 60 Hz while 120 Hz displays run Desktop, Dock, and Window Drag at 120 Hz."""
    text = text.replace('<Setting id="-1" strategy="14">', '<Setting id="-1" strategy="12">', 1)
    for scene in (
        "WINDOW_MOVE",
        "WINDOW_DRAG",
        "WINDOW_SPLIT",
        "WINDOW_SPLIT_PRE",
        "WINDOW_SPLIT_RECOVER",
        "APPCENTER_SWIPE_MOVING",
        "ENTER_APPCENTER",
        "ENTER_RECENTVIEW",
        "EXIT_RECENTVIEW",
        "SWITCH_DESKTOP",
    ):
        text = re.sub(
            rf'(<Scene\s+name="{scene}"\s+strategy=")(?:4|9)(")',
            r'\g<1>12\g<2>',
            text,
        )
    return text


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Patch HarmonyOS musl and config files for guest VM")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_musl = sub.add_parser("patch-musl", help="Patch ld-musl-aarch64.so.1 and generate .stubs")
    p_musl.add_argument("--input", required=True, type=Path)
    p_musl.add_argument("--output", required=True, type=Path)
    p_musl.add_argument("--stubs", required=True, type=Path)
    p_musl.add_argument("--entry-file", required=True, type=Path)
    p_musl.add_argument("--calls-file", required=True, type=Path)

    p_audio = sub.add_parser("amend-audio")
    p_audio.add_argument("--input", required=True, type=Path)
    p_audio.add_argument("--output", required=True, type=Path)

    p_rss = sub.add_parser("amend-rss")
    p_rss.add_argument("--input", required=True, type=Path)
    p_rss.add_argument("--output", required=True, type=Path)

    p_hgm = sub.add_parser("amend-hgm")
    p_hgm.add_argument("--input", required=True, type=Path)
    p_hgm.add_argument("--output", required=True, type=Path)

    p_init = sub.add_parser("amend-init-cfg")
    p_init.add_argument("--theirs", type=Path)
    p_init.add_argument("--ours", required=True, type=Path)
    p_init.add_argument("--root", type=Path, help="Guest rootfs directory for resolving hdf_devhost.cfg imports")
    p_init.add_argument("--output", required=True, type=Path)
    p_init.add_argument("--export", action="append", default=[], help="KEY=VALUE pre-init export")

    args = parser.parse_args(argv)
    if args.cmd == "patch-musl":
        entry = int(args.entry_file.read_text().strip(), 16)
        ours = parse_calls_header(args.calls_file.read_text())
        pristine = restore_pristine(args.input.read_bytes())
        patched, stubs, count = patch_musl(pristine, entry, ours)
        args.output.write_bytes(patched)
        args.stubs.write_bytes(stubs)
        print(f"PATCHED_MUSL sites={count} entry={hex(entry)} stubs_bytes={len(stubs)}")
        return 0
    if args.cmd == "amend-audio":
        args.output.write_text(amend_audio_policy(args.input.read_text(encoding="utf-8")), encoding="utf-8")
        return 0
    if args.cmd == "amend-rss":
        args.output.write_text(amend_resource_schedule(args.input.read_text(encoding="utf-8")), encoding="utf-8")
        return 0
    if args.cmd == "amend-hgm":
        args.output.write_text(amend_hgm_policy(args.input.read_text(encoding="utf-8")), encoding="utf-8")
        return 0
    if args.cmd == "amend-init-cfg":
        theirs = args.theirs.read_text(encoding="utf-8") if args.theirs and args.theirs.is_file() else None
        exports = []
        for item in args.export:
            k, v = item.split("=", 1)
            exports.append((k, v))
        out = amend_init_msh_cfg(theirs, args.ours.read_text(encoding="utf-8"), exports, args.root)
        args.output.write_text(out, encoding="utf-8")
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
