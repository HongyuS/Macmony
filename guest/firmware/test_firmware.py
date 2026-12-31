#!/usr/bin/env python3
"""Unit tests for guest/firmware/identity.py and guest/firmware/provision.py."""
from __future__ import annotations

import gzip
import hashlib
import io
import os
import struct
import sys
import tempfile
import unittest
import zipfile
import zlib
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import identity
import provision


def _make_cpio_newc(entries: list[tuple[str, int, bytes]]) -> bytes:
    """Build a valid SVR4 newc CPIO archive."""
    out = bytearray()
    for ino, (name, mode, body) in enumerate(entries, start=1):
        name_bytes = name.encode("utf-8") + b"\x00"
        hdr = (
            f"070701"
            f"{ino:08x}"
            f"{mode:08x}"
            f"{0:08x}{0:08x}"
            f"{1:08x}{0:08x}"
            f"{len(body):08x}"
            f"{0:08x}{0:08x}{0:08x}{0:08x}"
            f"{len(name_bytes):08x}"
            f"{0:08x}"
        ).encode("ascii")
        out.extend(hdr)
        out.extend(name_bytes)
        while len(out) % 4:
            out.append(0)
        out.extend(body)
        while len(out) % 4:
            out.append(0)
    trailer_name = b"TRAILER!!!\x00"
    hdr = f"070701{0:08x}{0:08x}{0:08x}{0:08x}{1:08x}{0:08x}{0:08x}{0:08x}{0:08x}{0:08x}{0:08x}{len(trailer_name):08x}{0:08x}".encode("ascii")
    out.extend(hdr)
    out.extend(trailer_name)
    while len(out) % 4:
        out.append(0)
    return bytes(out)


def _make_fake_update_zip(
    path: Path,
    partitions: list[tuple[str, bytes, str | None]],
    *,
    model: str = "HAD-W24",
    version_code: str = "20700105",
) -> None:
    """Create a minimal HOTA zip containing packageinfo.mbn and update.bin."""
    tlv_body = bytearray()
    for name, data, sha_override in partitions:
        name_field = name.encode("ascii")[:32].ljust(32, b"\x00")
        pad = bytes(15)
        size_field = struct.pack("<q", len(data))
        digest = bytes.fromhex(sha_override) if sha_override else hashlib.sha256(data).digest()
        entry = name_field + pad + size_field + digest
        assert len(entry) == 87
        tlv_body.extend(entry)

    tlv = struct.pack("<HH", 5, len(tlv_body)) + bytes(tlv_body)
    header_pad = tlv.ljust(65536, b"\x00")
    update_bin = header_pad + b"".join(data for _, data, _ in partitions)

    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("packageinfo.mbn", f"deviceModel={model}\nversionCode={version_code}\n")
        zf.writestr("update.bin", update_bin)


class IdentityTests(unittest.TestCase):
    def test_serial_format_and_uniqueness(self) -> None:
        s1 = identity.generate_serial()
        s2 = identity.generate_serial()
        self.assertEqual(len(s1), 16)
        self.assertTrue(s1.startswith("DRMY"))
        self.assertTrue(identity.validate_field("device.serial", s1))
        self.assertNotIn("I", s1[4:])
        self.assertNotIn("O", s1[4:])
        self.assertNotEqual(s1, s2)
        self.assertFalse(identity.validate_field("device.serial", "bad serial"))
        self.assertFalse(identity.validate_field("device.serial", "SHORT"))

    def test_had_w24_cmdline_and_trailing_space_rule(self) -> None:
        sn = "DRMY23456789ABCD"
        cmd = identity.build_cmdline(
            identity.DEFAULT_BASE_CMDLINE,
            serial=sn,
            zone="Asia/Shanghai",
            variant="HAD-W24",
            country="hw/cn",
        )
        self.assertTrue(cmd.endswith(" quiet\n"))
        self.assertIn(f"devmodel=HAD-W24 ", cmd)
        self.assertIn(f"certifiedModel=HAD-W24 ", cmd)
        self.assertIn(f"vendorcountry=hw/cn ", cmd)
        self.assertIn(f"oemSn={sn} ", cmd)
        self.assertIn(f"ohos.boot.sn={sn} ", cmd)
        self.assertEqual(identity.validate_cmdline(cmd, require_variant="HAD-W24"), [])

        # Idempotency check: rebuilding cmdline produces identical output.
        cmd2 = identity.build_cmdline(
            cmd,
            serial=sn,
            zone="Asia/Shanghai",
            variant="HAD-W24",
            country="hw/cn",
        )
        self.assertEqual(cmd, cmd2)

    def test_validate_cmdline_rejects_missing_sentinel(self) -> None:
        bad = "ohos.boot.hardware=msh devmodel=HAD-W24 certifiedModel=HAD-W24 vendorcountry=hw/cn oemSn=DRMY123456 ohos.boot.sn=DRMY123456\n"
        problems = identity.validate_cmdline(bad, require_variant="HAD-W24")
        self.assertTrue(any("sentinel" in p for p in problems), problems)
        self.assertTrue(any("ohos.boot.sn" in p for p in problems), problems)

    def test_container_identity_detection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cdir = Path(tmp) / "matebook-dev"
            root = cdir / "root"
            (root / "sys_prod" / "etc" / "param").mkdir(parents=True)
            (root / "sys_prod" / "etc" / "param" / "hw_defaults.para").write_text(
                'const.product.devicetype="2in1"\nconst.hds.immersive_material_level=1\n',
                encoding="utf-8",
            )
            (root / "sys_prod" / "variant" / "hw_oem" / "HAD-W24" / "etc" / "param").mkdir(parents=True)
            (root / "sys_prod" / "variant" / "hw_oem" / "HAD-W24" / "etc" / "param" / "hw_defaults.para").write_text(
                'const.product.name="HUAWEI MateBook Pro"\nconst.product.model="HAD-W24"\n',
                encoding="utf-8",
            )
            (root / "cust" / "hw" / "cn").mkdir(parents=True)

            ident = identity.resolve_container_identity(cdir, serial="DRMYABCDEF123456")
            self.assertEqual(ident["kind"], "pc")
            self.assertEqual(ident["devicetype"], "2in1")
            self.assertEqual(ident["devmodel"], "HAD-W24")
            self.assertEqual(ident["vendorcountry"], "hw/cn")
            self.assertIn("const.product.devicetype=2in1\n", str(ident["dsl_params"]))
            self.assertIn("const.hds.immersive_material_level=0\n", str(ident["dsl_params"]))

            identity.write_container_identity(cdir, ident)
            self.assertEqual(
                (root / ".fake" / "proc" / "cmdline").read_text(encoding="utf-8"),
                ident["cmdline"],
            )


class ProvisionTests(unittest.TestCase):
    def test_hota_url_validation(self) -> None:
        self.assertEqual(
            provision.validate_hota_url("http://update.dbankcdn.com/path/update.zip"),
            "https://update.dbankcdn.com/path/update.zip",
        )
        with self.assertRaises(ValueError):
            provision.validate_hota_url("https://example.com/update.zip")

    def test_zip_and_tlv_manifest_and_sha256_enforcement(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            zpath = tmp_path / "good.zip"
            parts = [
                ("system", b"\x00" * 65536 + b"SYS_PAYLOAD", None),
                ("vendor", b"VENDOR_DATA", None),
                ("sys_prod", b"SYSPROD_DATA", None),
                ("chip_prod", b"CHIPPROD_DATA", None),
            ]
            _make_fake_update_zip(zpath, parts)

            pack = provision.look_zip(provision.FileZipSource(zpath))
            self.assertEqual(pack.model, "HAD-W24")
            self.assertEqual(pack.version, "7.0.0.105")

            extracted: dict[str, bytes] = {}

            def take(part: provision.PartitionEntry, f: Path) -> None:
                extracted[part.name] = f.read_bytes()
                f.unlink()

            all_parts = provision._stream_extract_partitions(
                zpath, pack, tmp_path, {"system", "vendor", "sys_prod", "chip_prod"}, take
            )
            self.assertEqual([p.name for p in all_parts], ["system", "vendor", "sys_prod", "chip_prod"])
            self.assertEqual(extracted["system"], b"\x00" * 65536 + b"SYS_PAYLOAD")
            self.assertEqual(extracted["vendor"], b"VENDOR_DATA")

            # Corrupt SHA-256 must fail loudly and clean up the temporary image.
            bad_zip = tmp_path / "bad.zip"
            bad_parts = [
                ("system", b"SYS_DATA", "00" * 32),
                ("vendor", b"VENDOR_DATA", None),
                ("sys_prod", b"SYSPROD_DATA", None),
                ("chip_prod", b"CHIPPROD_DATA", None),
            ]
            _make_fake_update_zip(bad_zip, bad_parts)
            bad_pack = provision.look_zip(provision.FileZipSource(bad_zip))
            with self.assertRaisesRegex(RuntimeError, "SHA-256 mismatch"):
                provision._stream_extract_partitions(
                    bad_zip, bad_pack, tmp_path, {"system"}, lambda p, f: f.unlink()
                )
            self.assertFalse((tmp_path / "system.image").exists())

    def test_ramdisk_cpio_unpack_and_traversal_guard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            cpio_raw = _make_cpio_newc(
                [
                    ("bin", 0o040755, b""),
                    ("bin/updater", 0o100755, b"#!/bin/sh\necho ok\n"),
                    ("bin/sh", 0o120777, b"/bin/updater"),
                ]
            )
            ramdisk = tmp_path / "updater_ramdisk.image"
            ramdisk.write_bytes(b"\x00" * 2048 + gzip.compress(cpio_raw))

            out_dir = tmp_path / "recovery"
            count = provision.unpack_ramdisk(ramdisk, out_dir)
            self.assertEqual(count, 2)
            self.assertEqual((out_dir / "bin" / "updater").read_bytes(), b"#!/bin/sh\necho ok\n")
            self.assertEqual(os.readlink(out_dir / "bin" / "sh"), "../bin/updater")

            # Traversal entry must be rejected.
            bad_cpio = _make_cpio_newc([("../escape", 0o100644, b"x")])
            bad_rd = tmp_path / "bad_ramdisk.image"
            bad_rd.write_bytes(b"\x00" * 2048 + gzip.compress(bad_cpio))
            with self.assertRaisesRegex(ValueError, "Path traversal blocked"):
                provision.unpack_ramdisk(bad_rd, tmp_path / "recovery_bad")

    def test_partition_unique_bytes_counts_hardlinks_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp) / "system"
            pdir.mkdir()
            a = pdir / "a.bin"
            b = pdir / "b.bin"
            a.write_bytes(b"0123456789")
            os.link(a, b)
            files, hardlinks, unique_bytes = provision._partition_unique_bytes(pdir)
            self.assertEqual(files, 2)
            self.assertEqual(hardlinks, 1)
            self.assertEqual(unique_bytes, 10)

    def test_sparse_reclaim_helpers_tolerate_unsupported_or_missing_tools(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            mnt = Path(tmp) / "mnt"
            mnt.mkdir()
            img = Path(tmp) / "disk.ext4"
            img.write_bytes(b"\x00" * 4096)

            ok_proc = mock.Mock(returncode=0, stdout="/mnt: 4096 bytes trimmed\n", stderr="")
            err_proc = mock.Mock(returncode=1, stdout="", stderr="discard operation is not supported")

            with mock.patch("shutil.which", return_value=sys.executable), mock.patch(
                "subprocess.run", return_value=ok_proc
            ):
                self.assertTrue(provision._run_best_effort_trim(mnt))
                self.assertTrue(provision._punch_zero_holes(img))

            with mock.patch("shutil.which", return_value=sys.executable), mock.patch(
                "subprocess.run", return_value=err_proc
            ):
                self.assertFalse(provision._run_best_effort_trim(mnt))
                self.assertFalse(provision._punch_zero_holes(img))

            with mock.patch("shutil.which", return_value="/nonexistent/tool"):
                self.assertFalse(provision._run_best_effort_trim(mnt))
                self.assertFalse(provision._punch_zero_holes(img))


if __name__ == "__main__":
    unittest.main()
