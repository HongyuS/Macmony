#!/usr/bin/env python3
"""Unit tests for guest/runtime/patch_musl.py."""

import json
import struct
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import patch_musl as pm


def build_minimal_elf64_aarch64(insns: list[int], base_va: int = 0x1000) -> bytes:
    """Build a valid minimal ELF64 AArch64 binary with one RX PT_LOAD segment."""
    code = b"".join(struct.pack("<I", w & 0xFFFFFFFF) for w in insns)
    ehdr_size = 64
    phdr_size = 56
    code_off = 0x1000
    ehdr = bytearray(ehdr_size)
    struct.pack_into("<I", ehdr, 0, pm.ELF_MAGIC)
    ehdr[4] = 2  # ELFCLASS64
    ehdr[5] = 1  # ELFDATA2LSB
    struct.pack_into("<Q", ehdr, 32, ehdr_size)  # e_phoff
    struct.pack_into("<H", ehdr, 54, phdr_size)  # e_phentsize
    struct.pack_into("<H", ehdr, 56, 1)          # e_phnum

    phdr = struct.pack(
        "<IIQQQQQQ",
        1,          # PT_LOAD
        5,          # PF_R | PF_X
        code_off,   # p_offset
        base_va,    # p_vaddr
        base_va,    # p_paddr
        len(code),  # p_filesz
        len(code),  # p_memsz
        0x1000,     # p_align
    )
    pad = bytes(code_off - ehdr_size - phdr_size)
    return bytes(ehdr) + phdr + pad + code


class PatchMuslTests(unittest.TestCase):
    def test_patch_and_restore_roundtrip(self) -> None:
        # mov x8, #56 (openat, intercepted); svc #0
        # mov x8, #63 (read, NOT intercepted); svc #0
        # mov x8, #172 (getpid, intercepted); svc #0
        insns = [
            0xD2800008 | (56 << 5),
            pm.SVC0_INSN,
            0xD2800008 | (63 << 5),
            pm.SVC0_INSN,
            0xD2800008 | (172 << 5),
            pm.SVC0_INSN,
        ]
        elf = build_minimal_elf64_aarch64(insns)
        entry = 0x2000010000
        ours = {56, 172}

        patched, stubs, count = pm.patch_musl(elf, entry, ours)
        self.assertEqual(count, 2)
        self.assertEqual(struct.unpack_from("<Q", stubs, 0)[0], entry)
        # Syscall 63 (not in ours) must stay svc #0
        self.assertEqual(struct.unpack_from("<I", patched, 0x1000 + 3 * 4)[0], pm.SVC0_INSN)
        # Syscalls 56 and 172 must become unconditional branches (0x14xxxxxx)
        b0 = struct.unpack_from("<I", patched, 0x1000 + 1 * 4)[0]
        b2 = struct.unpack_from("<I", patched, 0x1000 + 5 * 4)[0]
        self.assertEqual(b0 & 0xFC000000, 0x14000000)
        self.assertEqual(b2 & 0xFC000000, 0x14000000)

        # restore_pristine must recover original bytes identically
        restored = pm.restore_pristine(patched)
        self.assertEqual(restored, elf)

    def test_parse_calls_header(self) -> None:
        calls = pm.parse_calls_header("#define CALLS(X) X(5)X(56)X(439)\n")
        self.assertEqual(calls, {5, 56, 439})

    def test_amend_init_msh_cfg_updates_hosts_and_exports(self) -> None:
        theirs = json.dumps({
            "services": [
                {"name": "composer_host", "path": ["/vendor/bin/hdf_devhost", "-i", "42", "-n", "composer_host"]},
                {"name": "usb_host", "path": ["/vendor/bin/hdf_devhost", "-i", "99", "-n", "usb_host"]},
            ]
        })
        ours = json.dumps({
            "jobs": [{"name": "pre-init", "cmds": ["export PATH /bin"]}],
            "services": [
                {"name": "composer_host", "path": ["/vendor/bin/hdf_devhost", "-i", "8", "-n", "composer_host"]},
            ],
        })
        out = json.loads(
            pm.amend_init_msh_cfg(
                theirs,
                ours,
                [("MACMONY_VK_ICD", "/vendor/lib64/passthrough/libvulkan_lvp.so"), ("MACMONY_DISP_TRANSPORT", "vsock")],
            )
        )
        by_name = {s["name"]: s for s in out["services"]}
        self.assertEqual(by_name["composer_host"]["path"][2], "42")
        self.assertIn("usb_host", by_name)
        self.assertIn("export MACMONY_VK_ICD /vendor/lib64/passthrough/libvulkan_lvp.so", out["jobs"][0]["cmds"])
        self.assertIn("export MACMONY_DISP_TRANSPORT vsock", out["jobs"][0]["cmds"])

    def test_amend_init_msh_cfg_syncs_location_host_from_firmware(self) -> None:
        theirs = json.dumps({
            "services": [
                {"name": "composer_host", "path": ["/vendor/bin/hdf_devhost", "-i", "9", "-n", "composer_host"]},
                {"name": "location_host", "path": ["/vendor/bin/hdf_devhost", "-i", "19", "-n", "location_host"]},
                {"name": "dcamera_host", "path": ["/vendor/bin/hdf_devhost", "-i", "22", "-n", "dcamera_host"]},
            ]
        })
        ours = json.dumps({
            "jobs": [{"name": "pre-init", "cmds": ["export PATH /bin"]}],
            "services": [
                {"name": "msh_zone", "path": ["/vendor/bin/msh_zone", "/dev/msh/zone"]},
                {"name": "composer_host", "path": ["/vendor/bin/hdf_devhost", "-i", "8", "-n", "composer_host"]},
                {"name": "dcamera_host", "path": ["/vendor/bin/hdf_devhost", "-i", "19", "-n", "dcamera_host"]},
                {
                    "name": "location_host",
                    "path": ["/vendor/bin/hdf_devhost", "-i", "18", "-n", "location_host"],
                    "uid": "location_host",
                    "gid": ["location_host", "system", "gps"],
                    "secon": "u:r:location_host:s0",
                },
            ],
        })
        out = json.loads(pm.amend_init_msh_cfg(theirs, ours))
        by_name = {s["name"]: s for s in out["services"]}
        self.assertIn("msh_zone", by_name)
        self.assertEqual(by_name["composer_host"]["path"], ["/vendor/bin/hdf_devhost", "-i", "9", "-n", "composer_host"])
        self.assertEqual(by_name["location_host"]["path"], ["/vendor/bin/hdf_devhost", "-i", "19", "-n", "location_host"])
        self.assertEqual(by_name["location_host"]["gid"], ["location_host", "system", "gps"])
        self.assertEqual(by_name["dcamera_host"]["path"], ["/vendor/bin/hdf_devhost", "-i", "22", "-n", "dcamera_host"])

    def test_amend_init_msh_cfg_omits_location_host_when_absent_in_firmware(self) -> None:
        theirs = json.dumps({
            "services": [
                {"name": "composer_host", "path": ["/vendor/bin/hdf_devhost", "-i", "9", "-n", "composer_host"]},
            ]
        })
        ours = json.dumps({
            "jobs": [{"name": "pre-init", "cmds": ["export PATH /bin"]}],
            "services": [
                {"name": "msh_zone", "path": ["/vendor/bin/msh_zone", "/dev/msh/zone"]},
                {"name": "composer_host", "path": ["/vendor/bin/hdf_devhost", "-i", "8", "-n", "composer_host"]},
                {
                    "name": "location_host",
                    "path": ["/vendor/bin/hdf_devhost", "-i", "18", "-n", "location_host"],
                    "uid": "location_host",
                    "gid": ["location_host", "system", "gps"],
                    "secon": "u:r:location_host:s0",
                },
            ],
        })
        out = json.loads(pm.amend_init_msh_cfg(theirs, ours))
        by_name = {s["name"]: s for s in out["services"]}
        self.assertIn("msh_zone", by_name)
        self.assertEqual(by_name["composer_host"]["path"][2], "9")
        self.assertNotIn("location_host", by_name)

        # Without firmware hdf_devhost.cfg, base location_host entry is preserved.
        out_no_fw = json.loads(pm.amend_init_msh_cfg(None, ours))
        by_name_no_fw = {s["name"]: s for s in out_no_fw["services"]}
        self.assertIn("location_host", by_name_no_fw)
        self.assertEqual(by_name_no_fw["location_host"]["path"][2], "18")

    def test_amend_resource_schedule_strips_bare_devhost(self) -> None:
        raw = json.dumps({
            "services": [
                {"name": "pin_auth_host", "path": ["/vendor/bin/hdf_devhost"]},
                {"name": "rss", "path": ["/system/bin/sa_main", "/system/profile/rss.json"]},
            ]
        })
        out = json.loads(pm.amend_resource_schedule(raw))
        self.assertEqual([s["name"] for s in out["services"]], ["rss"])

    def test_amend_audio_policy_strips_fast_voip_pipes(self) -> None:
        xml = (
            '<adapter name="primary" supportPipes="primary_out,fast_out,voip_out">'
            '<pipe name="primary_out"><flag>FLAG_NORMAL</flag></pipe>'
            '<pipe name="fast_out"><flag>FLAG_FAST</flag></pipe>'
            '<pipe name="voip_out"><flag>FLAG_VOIP</flag></pipe>'
            '</adapter>'
        )
        out = pm.amend_audio_policy(xml)
        self.assertIn('supportPipes="primary_out"', out)
        self.assertNotIn("fast_out", out)
        self.assertNotIn("voip_out", out)


if __name__ == "__main__":
    unittest.main()
