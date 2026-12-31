#!/usr/bin/env python3
"""Reproducible HarmonyOS PC firmware provisioner for macOS hosts.

Downloads, SHA-256 verifies, and unpacks official Huawei HOTA firmware packages
(default: MateBook Pro HAD-W24, HarmonyOS 7.0.0.105 SP10) into an external data
directory outside any git repository.

Format parsing handles ZIP64 EOCD, packageinfo.mbn, update.bin TLV type-5
manifests, per-partition SHA-256 verification, gzipped CPIO recovery ramdisks,
and rootfs symlink layouts, using the natively compiled guest/firmware/image.cc
unpacker for EROFS and ext4 partition images.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zlib
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Iterable, Sequence

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from identity import (
    DEFAULT_BASE_CMDLINE,
    DEVICETYPE_PARAM,
    detect_devicetype,
    detect_kind,
    resolve_container_identity,
    validate_cmdline,
    write_container_identity,
)

HOTA_BASE = "https://update.dbankcdn.com/download/data/pub_13/HWHOTA_hota_900_9"
ALLOWED_HOTA_HOSTS = ("dbankcdn.com", "dbankcdn.cn", "hicloud.com", "huawei.com")

DEFAULT_OFFER_ID = "matebook-7.0.0.105"
DEFAULT_LLM_SKIP_PATH = "/sys_prod/variant/region_comm/china/ai_model/llm"
DEFAULT_MIN_FREE_GIB = 30
DEFAULT_EXT4_SIZE_GIB = 20
DEFAULT_EXT4_BUILDER_IMAGE = "macmony-firmware-builder:alpine3.25"

WANTED_PARTITIONS = (
    "system",
    "chip_prod",
    "sys_prod",
    "vendor",
    "cust",
    "updater_ramdisk",
    "updater_ramdisk_a",
)
REQUIRED_PARTITIONS = ("system", "vendor", "sys_prod", "chip_prod")

ROOTFS_SYMLINKS = (
    ("bin", "system/bin"),
    ("lib", "system/lib"),
    ("etc", "system/etc"),
    ("usr", "system/usr"),
    ("init", "system/bin/init"),
    ("chipset", "vendor"),
)

ROOTFS_DIRS = (
    "data",
    "dev",
    "log",
    "mnt",
    "storage",
    "config",
    "tmp",
    "updater",
    "eng_system",
    "eng_chipset",
    "module_update",
)

ZERO_BLOCK = bytes(65536)


@dataclass(frozen=True)
class Offer:
    id: str
    name: str
    version: str
    kind: str
    model: str
    url: str
    size: int


OFFERS: dict[str, Offer] = {
    "matebook-7.0.0.105": Offer(
        id="matebook-7.0.0.105",
        name="MateBook Pro",
        version="7.0.0.105 SP10",
        kind="pc",
        model="HAD-W24",
        url=f"{HOTA_BASE}/b3/v3/1T3Rl5lJSrmu4ysms3HOZw/full/update_full_base.zip",
        size=11960779168,
    ),
    "pura70-7.0.0.107": Offer(
        id="pura70-7.0.0.107",
        name="Pura 70 Pro+",
        version="7.0.0.107 SP8",
        kind="phone",
        model="HBN-AL00;HBN-AL10;HBN-AL80",
        url=f"{HOTA_BASE}/6e/v3/v8JuxUb2TBejup8P2vgrrQ/full/update_full_base.zip",
        size=7050120690,
    ),
}


@dataclass(frozen=True)
class PackInfo:
    model: str
    version_code: str
    version: str
    update_bin_offset: int
    update_bin_packed: int
    update_bin_size: int


@dataclass(frozen=True)
class PartitionEntry:
    name: str
    offset: int
    size: int
    sha256: str


# ---- Safety & host environment helpers ----


def is_inside_git_repo(path: Path) -> bool:
    """Return True if path resides inside a git working tree."""
    cur = path.resolve()
    for candidate in (cur, *cur.parents):
        if (candidate / ".git").exists():
            return True
    return False


def guard_external_path(path: Path, label: str, allow_inside_git: bool = False) -> None:
    if not allow_inside_git and is_inside_git_repo(path):
        raise RuntimeError(
            f"Refusing to write {label} inside a git repository: {path}. "
            "Set MACMONY_DATA_DIR or pass --firmware-dir / --container-dir outside git."
        )


def check_free_space(path: Path, min_gib: float) -> tuple[int, int]:
    """Ensure the filesystem hosting path has at least min_gib GiB available."""
    probe = path
    while not probe.exists() and probe.parent != probe:
        probe = probe.parent
    usage = shutil.disk_usage(probe)
    min_bytes = int(min_gib * (1024**3))
    if usage.free < min_bytes:
        raise RuntimeError(
            f"Insufficient disk space on {probe}: "
            f"{usage.free / (1024**3):.2f} GiB free, require >= {min_gib:.1f} GiB"
        )
    return usage.free, usage.total


def is_case_sensitive_fs(directory: Path) -> bool:
    """Detect whether directory resides on a case-sensitive filesystem."""
    directory.mkdir(parents=True, exist_ok=True)
    probe_dir = Path(tempfile.mkdtemp(prefix=".macmony-case-", dir=directory))
    try:
        (probe_dir / "CaseProbe").write_bytes(b"1")
        (probe_dir / "caseprobe").write_bytes(b"2")
        return len(list(probe_dir.iterdir())) == 2
    finally:
        shutil.rmtree(probe_dir, ignore_errors=True)


def validate_hota_url(url: str) -> str:
    """Ensure URL targets an official Huawei HTTPS download host."""
    from urllib.parse import urlparse

    parsed = urlparse(url.strip())
    host = (parsed.hostname or "").lower()
    if parsed.scheme not in ("http", "https") or parsed.username or parsed.password or parsed.port is not None:
        raise ValueError(f"Unsupported HOTA URL: {url!r}")
    if not any(host == h or host.endswith(f".{h}") for h in ALLOWED_HOTA_HOSTS):
        raise ValueError(f"Host {host!r} is not an official Huawei HOTA host")
    path = parsed.path + (f"?{parsed.query}" if parsed.query else "")
    return f"https://{host}{path}"


def resolve_default_data_dir() -> Path:
    env_data = os.environ.get("MACMONY_DATA_DIR")
    if env_data:
        return Path(os.path.expandvars(env_data)).expanduser().resolve()
    xdg = os.environ.get("XDG_DATA_HOME")
    if xdg:
        return (Path(xdg).expanduser() / "macmony").resolve()
    return (Path.home() / ".local" / "share" / "macmony").resolve()


def resolve_firmware_dir(override: Path | None) -> Path:
    if override is not None:
        return override.expanduser().resolve()
    env_fw = os.environ.get("MACMONY_FIRMWARE_DIR")
    if env_fw:
        return Path(os.path.expandvars(env_fw)).expanduser().resolve()
    return resolve_default_data_dir() / "firmware"


def resolve_containers_dir(override: Path | None) -> Path:
    if override is not None:
        return override.expanduser().resolve()
    env_c = os.environ.get("MACMONY_CONTAINERS_DIR")
    if env_c:
        return Path(os.path.expandvars(env_c)).expanduser().resolve()
    return resolve_default_data_dir() / "containers"


# ---- Random-access sources (local file or HTTPS Range) ----


class ZipSource:
    size: int

    def read_at(self, offset: int, length: int) -> bytes:
        raise NotImplementedError


class FileZipSource(ZipSource):
    def __init__(self, path: Path) -> None:
        self.path = path
        self.size = path.stat().st_size

    def read_at(self, offset: int, length: int) -> bytes:
        with self.path.open("rb") as f:
            f.seek(offset)
            data = f.read(length)
        if len(data) != length:
            raise EOFError(f"Short read at {offset}: got {len(data)} of {length} bytes")
        return data


class HttpRangeZipSource(ZipSource):
    def __init__(self, url: str, timeout: int = 20) -> None:
        self.url = validate_hota_url(url)
        self.timeout = timeout
        req = urllib.request.Request(
            self.url,
            headers={"Range": "bytes=0-0", "Accept-Encoding": "identity"},
        )
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            if resp.status != 206:
                raise RuntimeError(f"HOTA server returned HTTP {resp.status} for range probe")
            content_range = resp.headers.get("Content-Range", "")
            if "/" not in content_range:
                raise RuntimeError(f"HOTA server did not return Content-Range: {content_range!r}")
            self.size = int(content_range.rsplit("/", 1)[1])
            self.etag = resp.headers.get("ETag", "")

    def read_at(self, offset: int, length: int) -> bytes:
        if length == 0:
            return b""
        end = offset + length - 1
        req = urllib.request.Request(
            self.url,
            headers={"Range": f"bytes={offset}-{end}", "Accept-Encoding": "identity"},
        )
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            if resp.status != 206:
                raise RuntimeError(f"HOTA server returned HTTP {resp.status} for bytes={offset}-{end}")
            data = resp.read()
        if len(data) != length:
            raise EOFError(f"Short HTTP read at {offset}: got {len(data)} of {length} bytes")
        return data


# ---- ZIP64 + update.bin TLV parsing (mirrors Firmware.kt) ----


def format_version_code(code: str) -> str:
    """Convert Huawei numeric versionCode (e.g. 20700105) to dotted version (7.0.0.105)."""
    c = code.strip()
    if len(c) == 8 and c.isdigit():
        return f"{int(c[1:3])}.{int(c[3])}.{int(c[4])}.{int(c[5:8])}"
    return c


def parse_settings_kv(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in text.splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def look_zip(source: ZipSource) -> PackInfo:
    """Parse ZIP64 EOCD + central directory to locate package_info and update.bin."""
    tail_len = min(source.size, 70000)
    tail = source.read_at(source.size - tail_len, tail_len)

    eocd = -1
    for i in range(tail_len - 22, -1, -1):
        if struct.unpack_from("<I", tail, i)[0] == 0x06054B50:
            comment_len = struct.unpack_from("<H", tail, i + 20)[0]
            if i + 22 + comment_len == tail_len:
                eocd = i
                break
    if eocd < 0:
        raise ValueError("Not a valid ZIP archive (EOCD signature not found)")

    count = struct.unpack_from("<H", tail, eocd + 10)[0]
    cd_size = struct.unpack_from("<I", tail, eocd + 12)[0]
    cd_offset = struct.unpack_from("<I", tail, eocd + 16)[0]

    if count == 0xFFFF or cd_size == 0xFFFFFFFF or cd_offset == 0xFFFFFFFF:
        if eocd < 20 or struct.unpack_from("<I", tail, eocd - 20)[0] != 0x07064B50:
            raise ValueError("ZIP64 EOCD locator missing")
        z64_off = struct.unpack_from("<Q", tail, eocd - 12)[0]
        z64 = source.read_at(z64_off, 56)
        if struct.unpack_from("<I", z64, 0)[0] != 0x06064B50:
            raise ValueError("ZIP64 EOCD record signature invalid")
        count = struct.unpack_from("<Q", z64, 32)[0]
        cd_size = struct.unpack_from("<Q", z64, 40)[0]
        cd_offset = struct.unpack_from("<Q", z64, 48)[0]

    if cd_size > (1 << 20) or count > 1000 or cd_offset < 0 or cd_offset > source.size - cd_size:
        raise ValueError("ZIP central directory bounds are out of range")

    cd = source.read_at(cd_offset, cd_size)
    pos = 0
    info_text = ""
    update_bin: tuple[int, int, int] | None = None

    for _ in range(count):
        if pos + 46 > cd_size or struct.unpack_from("<I", cd, pos)[0] != 0x02014B50:
            raise ValueError("Damaged ZIP central directory entry")
        method = struct.unpack_from("<H", cd, pos + 10)[0]
        packed = struct.unpack_from("<I", cd, pos + 20)[0]
        plain = struct.unpack_from("<I", cd, pos + 24)[0]
        name_len = struct.unpack_from("<H", cd, pos + 28)[0]
        extra_len = struct.unpack_from("<H", cd, pos + 30)[0]
        comment_len = struct.unpack_from("<H", cd, pos + 32)[0]
        local_off = struct.unpack_from("<I", cd, pos + 42)[0]

        name = cd[pos + 46 : pos + 46 + name_len].decode("utf-8", errors="replace")
        ex_pos = pos + 46 + name_len
        ex_end = ex_pos + extra_len
        while ex_pos + 4 <= ex_end:
            ex_id, ex_sz = struct.unpack_from("<HH", cd, ex_pos)
            if ex_id == 1:
                q = ex_pos + 4
                if plain == 0xFFFFFFFF:
                    plain = struct.unpack_from("<Q", cd, q)[0]
                    q += 8
                if packed == 0xFFFFFFFF:
                    packed = struct.unpack_from("<Q", cd, q)[0]
                    q += 8
                if local_off == 0xFFFFFFFF:
                    local_off = struct.unpack_from("<Q", cd, q)[0]
            ex_pos += 4 + ex_sz
        pos = ex_end + comment_len

        if name in ("update.bin", "package_info", "packageinfo.mbn"):
            lh = source.read_at(local_off, 30)
            if struct.unpack_from("<I", lh, 0)[0] != 0x04034B50:
                raise ValueError(f"Damaged local file header for {name}")
            lh_nl = struct.unpack_from("<H", lh, 26)[0]
            lh_el = struct.unpack_from("<H", lh, 28)[0]
            body_off = local_off + 30 + lh_nl + lh_el
            if body_off + packed > source.size:
                raise ValueError(f"ZIP entry {name} extends past EOF")
            if name == "update.bin":
                if method != 8:
                    raise ValueError(f"Unsupported compression method {method} for update.bin (expected DEFLATE=8)")
                update_bin = (body_off, packed, plain)
            elif not info_text and packed < 65536:
                raw = source.read_at(body_off, packed)
                if method == 0:
                    info_text = raw.decode("utf-8", errors="replace")
                elif method == 8:
                    info_text = zlib.decompress(raw, -zlib.MAX_WBITS).decode("utf-8", errors="replace")

    if update_bin is None:
        raise ValueError("ZIP does not contain update.bin (not a full HOTA package)")

    kv = parse_settings_kv(info_text)
    version_code = kv.get("versionCode", "")
    return PackInfo(
        model=kv.get("deviceModel", ""),
        version_code=version_code,
        version=format_version_code(version_code),
        update_bin_offset=update_bin[0],
        update_bin_packed=update_bin[1],
        update_bin_size=update_bin[2],
    )


def parse_update_bin_parts(head: bytes, total_size: int) -> list[PartitionEntry]:
    """Parse update.bin TLV type-5 partition manifest (87 bytes per entry)."""
    pos = 0
    while pos + 4 <= len(head):
        tag, length = struct.unpack_from("<HH", head, pos)
        if tag == 5:
            if length % 87 != 0 or pos + 4 + length > len(head):
                break
            raw_entries: list[tuple[str, int, str]] = []
            for k in range(length // 87):
                off = pos + 4 + k * 87
                raw_name = head[off : off + 32].split(b"\x00", 1)[0].decode("ascii", errors="replace").lstrip("/")
                part_size = struct.unpack_from("<q", head, off + 47)[0]
                part_sha = head[off + 55 : off + 87].hex()
                raw_entries.append((raw_name, part_size, part_sha))
            at = total_size - sum(sz for _, sz, _ in raw_entries)
            if any(sz < 0 for _, sz, _ in raw_entries) or at < pos + 4 + length or at > len(head) + 65536:
                break
            entries: list[PartitionEntry] = []
            for name, sz, sha in raw_entries:
                entries.append(PartitionEntry(name=name, offset=at, size=sz, sha256=sha))
                at += sz
            return entries
        pos += 4 + length
    raise ValueError("Unrecognized update.bin TLV header (type-5 partition table not found)")


# ---- Recovery ramdisk (gzipped newc CPIO) unpacker ----


def _safe_below(root: Path, rel_name: str) -> Path | None:
    parts = [p for p in rel_name.split("/") if p and p != "."]
    if ".." in parts:
        raise ValueError(f"Path traversal blocked: {rel_name!r}")
    if not parts:
        return None
    cur = root
    for seg in parts[:-1]:
        cur = cur / seg
        if cur.is_symlink():
            raise ValueError(f"Symlink component blocked on path: {rel_name!r}")
        cur.mkdir(parents=True, exist_ok=True)
    return cur / parts[-1]


def _replace_entry(path: Path) -> None:
    if path.is_symlink() or path.is_file():
        path.unlink()


def unpack_ramdisk(image_path: Path, recovery_dir: Path) -> int:
    """Unpack Huawei updater_ramdisk (2 KB header + gzipped SVR4 newc CPIO)."""
    raw = image_path.read_bytes()
    gz_off = raw.find(b"\x1f\x8b\x08")
    if gz_off < 0:
        raise ValueError(f"No gzip stream found in {image_path.name}")

    recovery_dir.mkdir(parents=True, exist_ok=True)
    files_extracted = 0
    with gzip.GzipFile(fileobj=io.BytesIO(raw[gz_off:])) as gz:
        pos = 0

        def read_exact(n: int) -> bytes:
            nonlocal pos
            buf = gz.read(n)
            if len(buf) != n:
                raise EOFError("Truncated recovery CPIO archive")
            pos += n
            return buf

        def align4() -> None:
            rem = pos % 4
            if rem:
                read_exact(4 - rem)

        while True:
            hdr = read_exact(110).decode("ascii")
            if not hdr.startswith("07070"):
                raise ValueError(f"Invalid CPIO header magic: {hdr[:6]!r}")
            mode = int(hdr[14:22], 16)
            filesize = int(hdr[54:62], 16)
            namesize = int(hdr[94:102], 16)
            if filesize > (1 << 28) or namesize > 4096 or namesize == 0:
                raise ValueError(f"Invalid CPIO entry sizes: filesize={filesize}, namesize={namesize}")
            name = read_exact(namesize)[:-1].decode("utf-8", errors="replace")
            align4()
            if name == "TRAILER!!!":
                return files_extracted
            body = read_exact(filesize)
            align4()
            dest = _safe_below(recovery_dir, name)
            if dest is None:
                continue
            ftype = mode & 0o170000
            if ftype == 0o040000:
                dest.mkdir(parents=True, exist_ok=True)
            elif ftype == 0o120000:
                target = body.decode("utf-8", errors="replace")
                if target.startswith("/"):
                    depth = len([p for p in name.split("/") if p and p != "."]) - 1
                    target = ("../" * depth) + (target.lstrip("/") or ".")
                _replace_entry(dest)
                os.symlink(target, dest)
                files_extracted += 1
            elif ftype == 0o100000:
                _replace_entry(dest)
                dest.write_bytes(body)
                if mode & 0o111:
                    dest.chmod((mode & 0o777) | 0o700)
                else:
                    dest.chmod((mode & 0o777) | 0o600)
                files_extracted += 1


# ---- Native EROFS/ext4 unpacker builder (guest/firmware/image.cc) ----


def build_native_image_tool(cache_dir: Path) -> Path:
    """Compile guest/firmware/image.cc natively with clang++/g++ into an external OS/arch cache."""
    src = REPO_ROOT / "guest" / "firmware" / "image.cc"
    if not src.is_file():
        raise FileNotFoundError(f"Expected guest/firmware/image.cc at {src}")
    cache_dir.mkdir(parents=True, exist_ok=True)
    arch = os.uname().machine
    binary = cache_dir / f"image-{sys.platform}-{arch}"
    if binary.is_file() and binary.stat().st_mtime >= src.stat().st_mtime:
        return binary

    compiler = shutil.which("clang++") or shutil.which("g++") or shutil.which("c++")
    if not compiler:
        raise RuntimeError("No C++20 compiler (clang++ or g++) found in PATH")

    tmp_bin = cache_dir / f"{binary.name}.tmp.{os.getpid()}"
    cmd = [compiler, "-std=c++20", "-O2", "-DMAIN", "-o", str(tmp_bin), str(src)]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        tmp_bin.unlink(missing_ok=True)
        raise RuntimeError(f"Failed to build guest/firmware/image.cc:\n{res.stderr.strip()}")
    os.replace(tmp_bin, binary)
    return binary


# ---- Download ----


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def download_firmware(
    offer: Offer,
    firmware_dir: Path,
    *,
    connections: int = 16,
    allow_inside_git: bool = False,
) -> Path:
    """Download an official HOTA firmware zip with resume support."""
    dest_dir = firmware_dir / offer.id
    guard_external_path(dest_dir, "firmware download", allow_inside_git=allow_inside_git)
    dest_dir.mkdir(parents=True, exist_ok=True)
    zip_path = dest_dir / "update_full_base.zip"
    aria2_ctrl = dest_dir / "update_full_base.zip.aria2"

    if zip_path.is_file() and not aria2_ctrl.exists() and zip_path.stat().st_size == offer.size:
        print(f"[download] Cached firmware zip verified by size: {zip_path} ({offer.size} bytes)")
        return zip_path

    check_free_space(dest_dir, min_gib=max(offer.size / (1024**3) + 2.0, 15.0))
    url = validate_hota_url(offer.url)

    aria2c = shutil.which("aria2c")
    if aria2c:
        cmd = [
            aria2c,
            f"--dir={dest_dir}",
            "--out=update_full_base.zip",
            "--continue=true",
            f"--max-connection-per-server={connections}",
            f"--split={connections}",
            "--min-split-size=4M",
            "--max-tries=10",
            "--retry-wait=3",
            "--summary-interval=15",
            "--console-log-level=notice",
            url,
        ]
        print(f"[download] Fetching {offer.name} {offer.version} via aria2c ({connections} connections)...")
        res = subprocess.run(cmd)
        if res.returncode != 0:
            raise RuntimeError(f"aria2c failed with exit code {res.returncode}")
    else:
        curl = shutil.which("curl")
        if not curl:
            raise RuntimeError("Neither aria2c nor curl is available to download firmware")
        cmd = [curl, "-fL", "-C", "-", "--retry", "5", "--retry-delay", "3", "-o", str(zip_path), url]
        print(f"[download] Fetching {offer.name} {offer.version} via curl...")
        res = subprocess.run(cmd)
        if res.returncode != 0:
            raise RuntimeError(f"curl failed with exit code {res.returncode}")

    actual = zip_path.stat().st_size
    if actual != offer.size:
        raise RuntimeError(f"Downloaded size mismatch: got {actual} bytes, expected {offer.size} bytes")

    print(f"[download] Complete: {zip_path} ({actual} bytes)")
    return zip_path


# ---- Unpack & SHA-256 verification ----


def _stream_extract_partitions(
    zip_path: Path,
    pack: PackInfo,
    work_dir: Path,
    wanted: set[str],
    on_partition: Callable[[PartitionEntry, Path], None],
) -> list[PartitionEntry]:
    """Single-pass inflate of update.bin extracting & SHA-256 verifying wanted partitions."""
    decompressor = zlib.decompressobj(-zlib.MAX_WBITS)
    pos = 0
    remaining_packed = pack.update_bin_packed
    head_buf = bytearray()
    all_parts: list[PartitionEntry] | None = None
    plan: list[PartitionEntry] = []

    cur_file = None
    cur_path: Path | None = None
    cur_hasher = None

    def feed_output(buf: bytes, start_pos: int) -> None:
        nonlocal cur_file, cur_path, cur_hasher
        end_pos = start_pos + len(buf)
        mv = memoryview(buf)
        while plan and plan[0].offset < end_pos:
            part = plan[0]
            if cur_file is None:
                cur_path = work_dir / f"{part.name}.image"
                cur_path.unlink(missing_ok=True)
                cur_file = cur_path.open("wb")
                cur_file.truncate(part.size)
                cur_hasher = hashlib.sha256()

            a = max(0, part.offset - start_pos)
            e = min(len(buf), part.offset + part.size - start_pos)
            slice_mv = mv[a:e]
            cur_hasher.update(slice_mv)

            # Sparse write: skip all-zero 64 KiB aligned chunks.
            file_off = start_pos + a - part.offset
            q = a
            while q < e:
                chunk_len = min(65536 - ((file_off + (q - a)) & 65535), e - q)
                sub = buf[q : q + chunk_len]
                if sub != ZERO_BLOCK[:chunk_len]:
                    cur_file.seek(file_off + (q - a))
                    cur_file.write(sub)
                q += chunk_len

            if part.offset + part.size > end_pos:
                return

            cur_file.close()
            cur_file = None
            actual_sha = cur_hasher.hexdigest()
            cur_hasher = None
            extracted = cur_path
            cur_path = None
            if actual_sha != part.sha256:
                if extracted is not None:
                    extracted.unlink(missing_ok=True)
                raise RuntimeError(
                    f"SHA-256 mismatch for partition '{part.name}': "
                    f"got {actual_sha}, expected {part.sha256}"
                )
            plan.pop(0)
            assert extracted is not None
            on_partition(part, extracted)

    try:
        with zip_path.open("rb") as zf:
            zf.seek(pack.update_bin_offset)
            while all_parts is None or plan:
                if remaining_packed <= 0 and not decompressor.unconsumed_tail:
                    raise EOFError("Unexpected EOF while inflating update.bin")
                if decompressor.unconsumed_tail:
                    raw_in = decompressor.unconsumed_tail
                else:
                    to_read = min(1 << 18, remaining_packed)
                    raw_in = zf.read(to_read)
                    if not raw_in:
                        raise EOFError("Truncated update.bin stream")
                    remaining_packed -= len(raw_in)

                out = decompressor.decompress(raw_in, 1 << 20)
                if not out:
                    if decompressor.eof:
                        raise EOFError("update.bin deflate stream ended before all partitions were extracted")
                    continue

                if all_parts is None:
                    head_buf.extend(out)
                    pos += len(out)
                    if len(head_buf) < 65536:
                        continue
                    all_parts = parse_update_bin_parts(bytes(head_buf), pack.update_bin_size)
                    present = {p.name for p in all_parts}
                    missing_req = [r for r in REQUIRED_PARTITIONS if r not in present]
                    if missing_req:
                        raise RuntimeError(f"update.bin is missing required partitions: {', '.join(missing_req)}")
                    plan = [p for p in all_parts if p.name in wanted]
                    feed_output(bytes(head_buf), 0)
                    head_buf.clear()
                else:
                    feed_output(out, pos)
                    pos += len(out)
    finally:
        if cur_file is not None:
            cur_file.close()
        if cur_path is not None:
            cur_path.unlink(missing_ok=True)

    return all_parts or []


def prepare_rootfs_skeleton(root: Path, container_dir: Path | None = None) -> None:
    """Create standard HarmonyOS top-level symlinks and runtime mountpoint directories."""
    for link_name, target in ROOTFS_SYMLINKS:
        link_path = root / link_name
        if link_path.is_symlink() or link_path.is_file():
            link_path.unlink()
        if not link_path.exists():
            os.symlink(target, link_path)
    for d in ROOTFS_DIRS:
        (root / d).mkdir(parents=True, exist_ok=True)
    if container_dir is not None:
        (container_dir / "run").mkdir(parents=True, exist_ok=True)
        (container_dir / "original").mkdir(parents=True, exist_ok=True)


def unpack_firmware(
    zip_path: Path,
    container_dir: Path,
    *,
    firmware_dir: Path,
    skip_paths: Sequence[str] = (DEFAULT_LLM_SKIP_PATH,),
    min_free_gib: float = DEFAULT_MIN_FREE_GIB,
    serial: str = "",
    zone: str = "UTC",
    clean: bool = False,
    allow_inside_git: bool = False,
) -> dict[str, object]:
    """Unpack and verify a HarmonyOS HOTA zip into container_dir."""
    guard_external_path(container_dir, "unpacked container", allow_inside_git=allow_inside_git)
    check_free_space(container_dir, min_gib=min_free_gib)

    source = FileZipSource(zip_path)
    pack = look_zip(source)
    print(
        f"[unpack] Package: model={pack.model} version={pack.version} "
        f"(code={pack.version_code}) update.bin={pack.update_bin_size} bytes"
    )

    image_bin = build_native_image_tool(firmware_dir / ".cache")
    print(f"[unpack] Native unpacker ready: {image_bin}")

    if clean and container_dir.exists():
        shutil.rmtree(container_dir)
    container_dir.mkdir(parents=True, exist_ok=True)
    root_dir = container_dir / "root"
    root_dir.mkdir(parents=True, exist_ok=True)

    case_sensitive = is_case_sensitive_fs(container_dir)
    if not case_sensitive:
        print(
            "[unpack] Note: target filesystem is case-insensitive (e.g. default APFS). "
            "Record noted in container.json."
        )

    t0 = time.monotonic()
    verified_partitions: list[dict[str, object]] = []

    def handle_partition(part: PartitionEntry, img_path: Path) -> None:
        dt = time.monotonic() - t0
        print(f"[unpack] {dt:6.1f}s verified SHA-256 {part.name} ({part.size} bytes, sha256={part.sha256[:16]}...)")
        try:
            if part.name.startswith("updater_ramdisk"):
                count = unpack_ramdisk(img_path, container_dir / "recovery")
                print(f"[unpack]   -> recovery/ ({count} entries)")
                verified_partitions.append(
                    {
                        "name": part.name,
                        "size": part.size,
                        "sha256": part.sha256,
                        "target": "recovery/",
                        "entries": count,
                    }
                )
            else:
                from_dir = "system" if part.name == "system" else ""
                as_dir = "" if part.name == "system" else f"/{part.name}"
                cmd = [str(image_bin), str(img_path), from_dir, as_dir, str(root_dir), *skip_paths]
                res = subprocess.run(cmd, capture_output=True, text=True)
                if res.returncode != 0:
                    raise RuntimeError(
                        f"guest/firmware/image unpack failed for {part.name} (rc={res.returncode}): "
                        f"{res.stdout.strip()} {res.stderr.strip()}"
                    )
                out_text = res.stdout.strip()
                reported_bytes = None
                parts_tok = out_text.split()
                if parts_tok and parts_tok[0].isdigit():
                    reported_bytes = int(parts_tok[0])
                print(f"[unpack]   -> {out_text}")
                verified_partitions.append(
                    {
                        "name": part.name,
                        "size": part.size,
                        "sha256": part.sha256,
                        "target": f"root/{part.name}",
                        "reported_bytes": reported_bytes,
                        "unpack_output": out_text,
                    }
                )
        finally:
            img_path.unlink(missing_ok=True)

    all_parts = _stream_extract_partitions(
        zip_path,
        pack,
        container_dir,
        set(WANTED_PARTITIONS),
        handle_partition,
    )
    prepare_rootfs_skeleton(root_dir, container_dir)

    # Preserve existing serial on re-unpack unless an explicit one is passed.
    existing_sn = serial
    if not existing_sn and (container_dir / "identity.json").is_file():
        try:
            prev = json.loads((container_dir / "identity.json").read_text(encoding="utf-8"))
            existing_sn = str(prev.get("oemSn", ""))
        except (OSError, ValueError):
            pass

    identity = resolve_container_identity(
        container_dir,
        serial=existing_sn,
        zone=zone,
        base_cmdline=DEFAULT_BASE_CMDLINE,
    )
    write_container_identity(container_dir, identity)

    elapsed = round(time.monotonic() - t0, 2)
    metadata: dict[str, object] = {
        "provisioned_at": datetime.now(timezone.utc).isoformat(),
        "elapsed_seconds": elapsed,
        "source_zip": str(zip_path),
        "source_zip_size": zip_path.stat().st_size,
        "model": pack.model,
        "version": pack.version,
        "version_code": pack.version_code,
        "kind": identity["kind"],
        "devicetype": identity["devicetype"],
        "devmodel": identity["devmodel"],
        "vendorcountry": identity["vendorcountry"],
        "host_case_sensitive_fs": case_sensitive,
        "skipped_paths": list(skip_paths),
        "all_manifest_partitions": [
            {"name": p.name, "size": p.size, "sha256": p.sha256} for p in all_parts
        ],
        "unpacked_partitions": verified_partitions,
    }
    (container_dir / "container.json").write_text(
        json.dumps(metadata, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )
    print(f"[unpack] Finished in {elapsed:.1f}s -> {container_dir}")
    return metadata


# ---- Verification ----


def _elf_aarch64_check(path: Path) -> tuple[bool, str]:
    if not path.is_file():
        return False, "missing"
    try:
        hdr = path.read_bytes()[:20]
    except OSError as exc:
        return False, f"read error: {exc}"
    if len(hdr) < 20 or hdr[:4] != b"\x7fELF":
        return False, "not an ELF binary"
    ei_class = hdr[4]
    e_machine = struct.unpack_from("<H", hdr, 18)[0]
    if ei_class != 2 or e_machine != 183:
        return False, f"unexpected ELF class={ei_class} machine={e_machine} (expected 64-bit AArch64=183)"
    return True, f"ELF64 AArch64 ({path.stat().st_size} bytes)"


def _partition_unique_bytes(part_dir: Path) -> tuple[int, int, int]:
    """Return (regular_files, hardlinks, unique_inode_bytes) for an unpacked partition subtree."""
    seen_ino: set[tuple[int, int]] = set()
    files = 0
    hardlinks = 0
    unique_bytes = 0
    for dirpath, _, filenames in os.walk(part_dir, followlinks=False):
        for name in filenames:
            fp = os.path.join(dirpath, name)
            try:
                st = os.lstat(fp)
            except OSError:
                continue
            if not stat.S_ISREG(st.st_mode):
                continue
            files += 1
            key = (st.st_dev, st.st_ino)
            if key in seen_ino:
                hardlinks += 1
            else:
                seen_ino.add(key)
                unique_bytes += st.st_size
    return files, hardlinks, unique_bytes


def verify_container(
    container_dir: Path,
    *,
    expect_llm_skipped: bool = True,
    require_zero_delta: bool = False,
) -> dict[str, object]:
    """Verify unpacked HarmonyOS PC rootfs integrity, required binaries, identity, and disk stats."""
    root = container_dir / "root"
    errors: list[str] = []

    required_elfs = (
        "system/bin/init",
        "system/lib/ld-musl-aarch64.so.1",
        "system/bin/render_service",
    )
    binary_report: dict[str, dict[str, object]] = {}
    for rel in required_elfs:
        p = root / rel
        ok, detail = _elf_aarch64_check(p)
        binary_report[rel] = {
            "ok": ok,
            "path": str(p),
            "size": p.stat().st_size if p.is_file() else 0,
            "detail": detail,
        }
        if not ok:
            errors.append(f"{rel}: {detail}")

    required_dirs = ("system", "vendor", "chip_prod", "sys_prod", "cust")
    dir_report: dict[str, bool] = {}
    for rel in required_dirs:
        exists = (root / rel).is_dir()
        dir_report[rel] = exists
        if not exists:
            errors.append(f"missing required directory: root/{rel}")

    devicetype = detect_devicetype(root)
    if devicetype != "2in1":
        errors.append(f"expected {DEVICETYPE_PARAM}=2in1, found {devicetype!r}")

    llm_dir = root / DEFAULT_LLM_SKIP_PATH.lstrip("/")
    llm_skipped = not llm_dir.exists()
    if expect_llm_skipped and not llm_skipped:
        errors.append(f"LLM weights directory was not skipped: {llm_dir}")

    cmdline_file = root / ".fake" / "proc" / "cmdline"
    cmdline_text = cmdline_file.read_text(encoding="utf-8") if cmdline_file.is_file() else ""
    cmdline_problems = validate_cmdline(cmdline_text, require_variant="HAD-W24")
    for prob in cmdline_problems:
        errors.append(f"cmdline: {prob}")

    # Verify per-partition byte accounting against guest/firmware/image.cc reported bytes.
    partition_audit: dict[str, dict[str, object]] = {}
    total_byte_delta = 0
    host_case_sensitive = is_case_sensitive_fs(container_dir)
    container_meta_path = container_dir / "container.json"
    if container_meta_path.is_file():
        try:
            meta = json.loads(container_meta_path.read_text(encoding="utf-8"))
            for item in meta.get("unpacked_partitions", []):
                pname = str(item.get("name", ""))
                reported = item.get("reported_bytes")
                if reported is None:
                    out_txt = str(item.get("unpack_output", "")).split()
                    if out_txt and out_txt[0].isdigit():
                        reported = int(out_txt[0])
                if pname in ("system", "chip_prod", "sys_prod", "vendor", "cust") and isinstance(reported, int):
                    pdir = root / pname
                    pfiles, phardlinks, punique = _partition_unique_bytes(pdir) if pdir.is_dir() else (0, 0, 0)
                    delta = punique - reported
                    total_byte_delta += abs(delta)
                    partition_audit[pname] = {
                        "reported_bytes": reported,
                        "actual_unique_bytes": punique,
                        "delta_bytes": delta,
                        "files": pfiles,
                        "hardlinks": phardlinks,
                    }
                    if require_zero_delta and delta != 0:
                        errors.append(
                            f"partition {pname} byte delta {delta:+d} "
                            f"(actual={punique}, reported={reported})"
                        )
        except (OSError, ValueError) as exc:
            errors.append(f"failed to read container.json: {exc}")
    elif require_zero_delta:
        errors.append("container.json missing; cannot audit per-partition byte deltas")

    if require_zero_delta and not host_case_sensitive:
        errors.append("target filesystem is not case-sensitive")

    # Compute exact file count, symlink count, and total allocated bytes.
    file_count = 0
    symlink_count = 0
    dir_count = 0
    apparent_bytes = 0
    allocated_bytes = 0
    for dirpath, dirnames, filenames in os.walk(container_dir, followlinks=False):
        dir_count += len(dirnames)
        for name in filenames:
            fp = os.path.join(dirpath, name)
            try:
                st = os.lstat(fp)
            except OSError:
                continue
            if stat.S_ISLNK(st.st_mode):
                symlink_count += 1
            else:
                file_count += 1
                apparent_bytes += st.st_size
                allocated_bytes += st.st_blocks * 512

    report = {
        "ok": len(errors) == 0,
        "container_dir": str(container_dir),
        "host_case_sensitive_fs": host_case_sensitive,
        "devicetype": devicetype,
        "kind": detect_kind(root),
        "llm_weights_skipped": llm_skipped,
        "binaries": binary_report,
        "directories": dir_report,
        "partition_audit": partition_audit,
        "total_abs_byte_delta": total_byte_delta,
        "cmdline": cmdline_text.rstrip("\n"),
        "stats": {
            "files": file_count,
            "symlinks": symlink_count,
            "directories": dir_count,
            "apparent_bytes": apparent_bytes,
            "allocated_bytes": allocated_bytes,
            "allocated_gib": round(allocated_bytes / (1024**3), 2),
        },
        "errors": errors,
    }
    return report


# ---- Case-sensitive ext4 disk image builder (Linux native / OrbStack Docker) ----


def _ensure_ext4_builder_image(image_tag: str) -> None:
    inspect = subprocess.run(["docker", "image", "inspect", image_tag], capture_output=True)
    if inspect.returncode == 0:
        return
    print(f"[ext4] Building Linux ARM64 builder image {image_tag}...")
    res = subprocess.run(
        [
            "docker",
            "build",
            "--platform",
            "linux/arm64",
            "-t",
            image_tag,
            "-f",
            str(SCRIPT_DIR / "Dockerfile"),
            str(SCRIPT_DIR),
        ]
    )
    if res.returncode != 0:
        raise RuntimeError(f"docker build failed for {image_tag} (rc={res.returncode})")


def _clone_or_copy(src: Path, dst: Path) -> str:
    """APFS copy-on-write clone when supported on macOS, else sparse copy."""
    dst.unlink(missing_ok=True)
    if sys.platform == "darwin":
        res = subprocess.run(["cp", "-c", str(src), str(dst)], capture_output=True)
        if res.returncode == 0:
            return "apfs-clone"
    res = subprocess.run(["cp", "--sparse=always", str(src), str(dst)], capture_output=True)
    if res.returncode == 0:
        return "sparse-copy"
    shutil.copy2(src, dst)
    return "copy"


def _run_best_effort_trim(mnt: Path) -> bool:
    """Issue FITRIM on a mounted ext4 filesystem so freed staging blocks become sparse holes."""
    fstrim = shutil.which("fstrim") or "/sbin/fstrim"
    if not Path(fstrim).exists():
        return False
    res = subprocess.run([fstrim, "-v", str(mnt)], capture_output=True, text=True)
    if res.returncode == 0:
        msg = (res.stdout or "").strip()
        if msg:
            print(f"[ext4] {msg}")
        return True
    err = (res.stderr or res.stdout or "").strip()
    print(f"[ext4] Note: fstrim skipped ({err or f'rc={res.returncode}'})")
    return False


def _punch_zero_holes(image_path: Path) -> bool:
    """Punch sparse holes for zero-filled runs in an offline disk image via fallocate --dig-holes."""
    fallocate = shutil.which("fallocate") or "/usr/bin/fallocate"
    if not Path(fallocate).exists() or not image_path.is_file():
        return False
    res = subprocess.run([fallocate, "-d", str(image_path)], capture_output=True, text=True)
    if res.returncode == 0:
        print(f"[ext4] Sparsified zero blocks with fallocate -d: {image_path.name}")
        return True
    err = (res.stderr or res.stdout or "").strip()
    print(f"[ext4] Note: fallocate -d skipped ({err or f'rc={res.returncode}'})")
    return False


def _build_ext4_inside_linux(
    zip_path: Path,
    base_ext4: Path,
    *,
    firmware_dir: Path,
    size_gib: int,
    label: str,
    skip_paths: Sequence[str],
    serial: str,
    zone: str,
    verify_out: Path | None,
    run_fsck: bool = True,
) -> dict[str, object]:
    """Create a sparse case-sensitive ext4 image, unpack firmware into it, verify zero delta, and run e2fsck."""
    mkfs = shutil.which("mkfs.ext4") or "/usr/sbin/mkfs.ext4"
    e2fsck = shutil.which("e2fsck") or "/usr/sbin/e2fsck"
    if not Path(mkfs).exists() or not Path(e2fsck).exists():
        raise RuntimeError("mkfs.ext4 and e2fsck are required inside Linux")

    base_ext4.parent.mkdir(parents=True, exist_ok=True)
    tmp_ext4 = base_ext4.parent / f".{base_ext4.name}.tmp.{os.getpid()}"
    tmp_ext4.unlink(missing_ok=True)

    mnt = Path(tempfile.mkdtemp(prefix="macmony-ext4-mnt-"))
    mounted = False
    loop_dev: str | None = None
    try:
        with tmp_ext4.open("wb") as f:
            f.truncate(size_gib * (1024**3))
        print(f"[ext4] Formatting {size_gib} GiB sparse ext4 ({label})...")
        subprocess.run(
            [mkfs, "-q", "-F", "-b", "4096", "-m", "1", "-L", label, str(tmp_ext4)],
            check=True,
        )
        loop_dev = subprocess.run(
            ["losetup", "--find", "--show", str(tmp_ext4)],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
        subprocess.run(["mount", "-t", "ext4", "-o", "rw,user_xattr", loop_dev, str(mnt)], check=True)
        mounted = True

        # Leave ~5 GiB safety margin inside the freshly created 20 GiB ext4 volume.
        unpack_firmware(
            zip_path,
            mnt,
            firmware_dir=firmware_dir,
            skip_paths=skip_paths,
            min_free_gib=min(15.0, float(size_gib) - 2.0),
            serial=serial,
            zone=zone,
            clean=False,
            allow_inside_git=False,
        )
        report = verify_container(
            mnt,
            expect_llm_skipped=bool(skip_paths),
            require_zero_delta=True,
        )
        if verify_out is not None:
            verify_out.parent.mkdir(parents=True, exist_ok=True)
            verify_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        if not report["ok"]:
            raise RuntimeError(
                "ext4 rootfs verification failed: " + "; ".join(str(e) for e in report["errors"])
            )

        subprocess.run(["sync"], check=True)
        _run_best_effort_trim(mnt)
        subprocess.run(["sync"], check=True)
        subprocess.run(["umount", str(mnt)], check=True)
        mounted = False
        subprocess.run(["blockdev", "--flushbufs", loop_dev], check=True)
        subprocess.run(["losetup", "-d", loop_dev], check=True)
        loop_dev = None
        subprocess.run(["sync"], check=True)
        _punch_zero_holes(tmp_ext4)

        if run_fsck:
            print(f"[ext4] Running e2fsck -fn on {tmp_ext4.name}...")
            fsck = subprocess.run([e2fsck, "-fn", str(tmp_ext4)], capture_output=True, text=True)
            combined = "\n".join(s for s in (fsck.stdout.strip(), fsck.stderr.strip()) if s)
            if combined:
                print(combined)
            if fsck.returncode != 0 or "Fix?" in combined or "Warning:" in combined:
                raise RuntimeError(f"e2fsck -fn reported issues (rc={fsck.returncode})")

        os.replace(tmp_ext4, base_ext4)
        return report
    finally:
        if mounted:
            subprocess.run(["umount", "-l", str(mnt)], capture_output=True)
        if loop_dev:
            subprocess.run(["losetup", "-d", loop_dev], capture_output=True)
        shutil.rmtree(mnt, ignore_errors=True)
        tmp_ext4.unlink(missing_ok=True)


def build_ext4_image(
    zip_path: Path,
    container_dir: Path,
    *,
    firmware_dir: Path,
    size_gib: int = DEFAULT_EXT4_SIZE_GIB,
    label: str = "macmony-rootfs",
    skip_paths: Sequence[str] = (DEFAULT_LLM_SKIP_PATH,),
    serial: str = "",
    zone: str = "UTC",
    builder_image: str = DEFAULT_EXT4_BUILDER_IMAGE,
    keep_base: bool = True,
    clone_working: bool = True,
    skip_inline_fsck: bool = False,
    allow_inside_git: bool = False,
) -> Path:
    """Build case-sensitive rootfs.base.ext4 + working rootfs.ext4 via Linux ARM64 (OrbStack Docker on macOS)."""
    guard_external_path(container_dir, "ext4 rootfs image", allow_inside_git=allow_inside_git)
    container_dir.mkdir(parents=True, exist_ok=True)
    # Require >= 20 GiB free on host volume for ~11 GiB sparse ext4 + safety headroom.
    check_free_space(container_dir, min_gib=20.0)

    if not serial and (container_dir / "identity.json").is_file():
        try:
            prev = json.loads((container_dir / "identity.json").read_text(encoding="utf-8"))
            serial = str(prev.get("oemSn", ""))
        except (OSError, ValueError):
            pass

    base_ext4 = container_dir / ("rootfs.base.ext4" if keep_base else "rootfs.ext4")
    work_ext4 = container_dir / "rootfs.ext4"
    verify_json = container_dir / "rootfs.ext4.verify.json"

    if sys.platform == "linux":
        _build_ext4_inside_linux(
            zip_path,
            base_ext4,
            firmware_dir=firmware_dir,
            size_gib=size_gib,
            label=label,
            skip_paths=skip_paths,
            serial=serial,
            zone=zone,
            verify_out=verify_json,
            run_fsck=not skip_inline_fsck,
        )
    else:
        if not shutil.which("docker"):
            raise RuntimeError("docker (OrbStack Linux) is required on macOS to build a case-sensitive ext4 image")
        _ensure_ext4_builder_image(builder_image)
        zip_resolved = zip_path.expanduser().resolve()
        fw_resolved = firmware_dir.expanduser().resolve()
        c_resolved = container_dir.expanduser().resolve()

        # Mount zip directory, firmware cache directory, output container dir, and repo (RO).
        inner_cmd = [
            "python3",
            "/repo/guest/firmware/provision.py",
            "build-ext4",
            "--zip",
            f"/zipdir/{zip_resolved.name}",
            "--container-dir",
            "/out",
            "--firmware-dir",
            "/fw",
            "--size-gib",
            str(size_gib),
            "--label",
            label,
            "--zone",
            zone,
            "--skip-inline-fsck",
        ]
        if serial:
            inner_cmd += ["--serial", serial]
        if not skip_paths:
            inner_cmd.append("--include-llm")
        if not keep_base:
            inner_cmd.append("--no-base")
        else:
            inner_cmd.append("--no-clone")

        docker_cmd = [
            "docker",
            "run",
            "--rm",
            "--privileged",
            "--platform",
            "linux/arm64",
            "-e",
            "PYTHONDONTWRITEBYTECODE=1",
            "-v",
            f"{REPO_ROOT}:/repo:ro",
            "-v",
            f"{zip_resolved.parent}:/zipdir:ro",
            "-v",
            f"{fw_resolved}:/fw",
            "-v",
            f"{c_resolved}:/out",
            builder_image,
            *inner_cmd,
        ]
        print(f"[ext4] Running case-sensitive ext4 unpack inside {builder_image}...")
        res = subprocess.run(docker_cmd)
        if res.returncode != 0:
            raise RuntimeError(f"Containerized ext4 build failed (rc={res.returncode})")

        # Run e2fsck -fn in a fresh container so VirtioFS reads the flushed host image cleanly.
        print(f"[ext4] Verifying {base_ext4.name} with e2fsck -fn in fresh container...")
        fsck = subprocess.run(
            [
                "docker",
                "run",
                "--rm",
                "--platform",
                "linux/arm64",
                "-v",
                f"{c_resolved}:/out:ro",
                builder_image,
                "e2fsck",
                "-fn",
                f"/out/{base_ext4.name}",
            ],
            capture_output=True,
            text=True,
        )
        combined = "\n".join(s for s in (fsck.stdout.strip(), fsck.stderr.strip()) if s)
        if combined:
            print(combined)
        if fsck.returncode != 0 or "Fix?" in combined or "Warning:" in combined:
            raise RuntimeError(f"Fresh-container e2fsck -fn failed (rc={fsck.returncode})")

    if keep_base and clone_working and base_ext4 != work_ext4:
        mode = _clone_or_copy(base_ext4, work_ext4)
        print(f"[ext4] Created working image via {mode}: {work_ext4}")

    return work_ext4 if (not keep_base or clone_working) else base_ext4


# ---- CLI ----


def _resolve_offer(name_or_url: str) -> Offer:
    if name_or_url in OFFERS:
        return OFFERS[name_or_url]
    raise ValueError(f"Unknown offer {name_or_url!r}. Available: {', '.join(sorted(OFFERS))}")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Provision and verify MateBook Pro HarmonyOS 7 PC firmware outside git repos.",
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_inspect = sub.add_parser("inspect", help="Inspect HOTA zip metadata and partition manifest")
    p_inspect.add_argument("source", nargs="?", default=DEFAULT_OFFER_ID, help="Offer ID, HTTPS URL, or local zip path")
    p_inspect.add_argument("--json", action="store_true")

    p_dl = sub.add_parser("download", help="Download official HOTA zip into external firmware dir")
    p_dl.add_argument("--offer", default=DEFAULT_OFFER_ID, choices=sorted(OFFERS))
    p_dl.add_argument("--firmware-dir", type=Path, default=None)
    p_dl.add_argument("--connections", type=int, default=16)
    p_dl.add_argument("--sha256", action="store_true", help="Compute and write update_full_base.zip.sha256")
    p_dl.add_argument("--allow-inside-git", action="store_true")

    p_unp = sub.add_parser("unpack", help="SHA-256 verify and unpack HOTA zip into container dir")
    p_unp.add_argument("--zip", type=Path, required=True, help="Path to local update_full_base.zip")
    p_unp.add_argument("--container-dir", type=Path, required=True, help="Output container directory")
    p_unp.add_argument("--firmware-dir", type=Path, default=None, help="Firmware cache dir for compiled image tool")
    p_unp.add_argument("--include-llm", action="store_true", help="Do not skip the ~4.7 GB local LLM weights")
    p_unp.add_argument("--min-free-gib", type=float, default=DEFAULT_MIN_FREE_GIB)
    p_unp.add_argument("--serial", default="", help="Explicit device serial (default: preserve or generate DRMY...)")
    p_unp.add_argument("--zone", default="UTC")
    p_unp.add_argument("--clean", action="store_true", help="Remove existing container directory before unpacking")
    p_unp.add_argument("--allow-inside-git", action="store_true")

    p_ver = sub.add_parser("verify", help="Verify unpacked container integrity and HAD-W24 cmdline")
    p_ver.add_argument("--container-dir", type=Path, required=True)
    p_ver.add_argument("--expect-llm-present", action="store_true")
    p_ver.add_argument("--require-zero-delta", action="store_true", help="Fail if any partition byte delta != 0 or FS is case-insensitive")
    p_ver.add_argument("--json", action="store_true")

    p_ext4 = sub.add_parser(
        "build-ext4",
        help="Unpack HOTA zip into a case-sensitive sparse ext4 disk image (uses Linux ARM64 Docker on macOS)",
    )
    p_ext4.add_argument("--zip", type=Path, required=True, help="Path to cached SHA-256 verified update_full_base.zip")
    p_ext4.add_argument("--container-dir", type=Path, required=True, help="Output directory for rootfs.base.ext4 and rootfs.ext4")
    p_ext4.add_argument("--firmware-dir", type=Path, default=None, help="Firmware cache dir for compiled image tool")
    p_ext4.add_argument("--size-gib", type=int, default=DEFAULT_EXT4_SIZE_GIB, help="Virtual ext4 size in GiB (default: 20)")
    p_ext4.add_argument("--label", default="macmony-rootfs", help="ext4 volume label")
    p_ext4.add_argument("--include-llm", action="store_true")
    p_ext4.add_argument("--serial", default="", help="Explicit device serial (default: preserve identity.json or generate DRMY...)")
    p_ext4.add_argument("--zone", default="UTC")
    p_ext4.add_argument("--builder-image", default=DEFAULT_EXT4_BUILDER_IMAGE)
    p_ext4.add_argument("--no-base", action="store_true", help="Write only rootfs.ext4 without rootfs.base.ext4")
    p_ext4.add_argument("--no-clone", action="store_true", help="Build rootfs.base.ext4 only without cloning to rootfs.ext4")
    p_ext4.add_argument("--skip-inline-fsck", action="store_true", help=argparse.SUPPRESS)
    p_ext4.add_argument("--allow-inside-git", action="store_true")

    p_all = sub.add_parser("provision", help="End-to-end download + SHA-256 verify + unpack + identity + verify")
    p_all.add_argument("--offer", default=DEFAULT_OFFER_ID, choices=sorted(OFFERS))
    p_all.add_argument("--firmware-dir", type=Path, default=None)
    p_all.add_argument("--container-dir", type=Path, default=None)
    p_all.add_argument("--container-name", default="matebook-dev")
    p_all.add_argument("--connections", type=int, default=16)
    p_all.add_argument("--include-llm", action="store_true")
    p_all.add_argument("--min-free-gib", type=float, default=DEFAULT_MIN_FREE_GIB)
    p_all.add_argument("--serial", default="")
    p_all.add_argument("--zone", default="UTC")
    p_all.add_argument("--clean", action="store_true")
    p_all.add_argument("--delete-zip", action="store_true", help="Delete downloaded zip after verified unpack")
    p_all.add_argument("--allow-inside-git", action="store_true")

    args = parser.parse_args(argv)

    if args.cmd == "inspect":
        target = args.source
        if target in OFFERS:
            src: ZipSource = HttpRangeZipSource(OFFERS[target].url)
        elif target.startswith("http://") or target.startswith("https://"):
            src = HttpRangeZipSource(target)
        else:
            src = FileZipSource(Path(target).expanduser().resolve())
        pack = look_zip(src)
        # Also read first 64 KiB of update.bin to inspect TLV partition manifest.
        head_compressed = src.read_at(pack.update_bin_offset, min(1 << 18, pack.update_bin_packed))
        head_plain = zlib.decompressobj(-zlib.MAX_WBITS).decompress(head_compressed, 1 << 18)
        parts = parse_update_bin_parts(head_plain, pack.update_bin_size)
        info = {
            "model": pack.model,
            "version": pack.version,
            "version_code": pack.version_code,
            "zip_size": src.size,
            "update_bin_packed": pack.update_bin_packed,
            "update_bin_size": pack.update_bin_size,
            "partitions": [
                {"name": p.name, "size": p.size, "wanted": p.name in WANTED_PARTITIONS, "sha256": p.sha256}
                for p in parts
            ],
        }
        if args.json:
            print(json.dumps(info, indent=2))
        else:
            print(f"model={pack.model} version={pack.version} zip={src.size} update.bin={pack.update_bin_size}")
            for p in parts:
                mark = "*" if p.name in WANTED_PARTITIONS else " "
                print(f"  [{mark}] {p.name:20s} {p.size:12d}  sha256={p.sha256}")
        return 0

    if args.cmd == "download":
        offer = _resolve_offer(args.offer)
        fw_dir = resolve_firmware_dir(args.firmware_dir)
        zip_path = download_firmware(
            offer, fw_dir, connections=args.connections, allow_inside_git=args.allow_inside_git
        )
        if args.sha256:
            digest = sha256_file(zip_path)
            (zip_path.parent / "update_full_base.zip.sha256").write_text(
                f"{digest}  {zip_path.name}\n", encoding="utf-8"
            )
            print(f"[download] SHA-256: {digest}")
        return 0

    if args.cmd == "unpack":
        fw_dir = resolve_firmware_dir(args.firmware_dir)
        skip = () if args.include_llm else (DEFAULT_LLM_SKIP_PATH,)
        unpack_firmware(
            args.zip.expanduser().resolve(),
            args.container_dir.expanduser().resolve(),
            firmware_dir=fw_dir,
            skip_paths=skip,
            min_free_gib=args.min_free_gib,
            serial=args.serial,
            zone=args.zone,
            clean=args.clean,
            allow_inside_git=args.allow_inside_git,
        )
        return 0

    if args.cmd == "verify":
        report = verify_container(
            args.container_dir.expanduser().resolve(),
            expect_llm_skipped=not args.expect_llm_present,
            require_zero_delta=args.require_zero_delta,
        )
        if args.json:
            print(json.dumps(report, indent=2))
        else:
            status = "PASS" if report["ok"] else "FAIL"
            stats = report["stats"]
            print(
                f"verify: {status} container={report['container_dir']} "
                f"devicetype={report['devicetype']} llm_skipped={report['llm_weights_skipped']} "
                f"delta={report['total_abs_byte_delta']}B files={stats['files']} "
                f"symlinks={stats['symlinks']} size={stats['allocated_gib']} GiB"
            )
            for name, b in report["binaries"].items():
                print(f"  [{'OK' if b['ok'] else 'FAIL'}] {name}: {b['detail']}")
            for err in report["errors"]:
                print(f"  ERROR: {err}", file=sys.stderr)
        return 0 if report["ok"] else 1

    if args.cmd == "build-ext4":
        fw_dir = resolve_firmware_dir(args.firmware_dir)
        skip = () if args.include_llm else (DEFAULT_LLM_SKIP_PATH,)
        out = build_ext4_image(
            args.zip.expanduser().resolve(),
            args.container_dir.expanduser().resolve(),
            firmware_dir=fw_dir,
            size_gib=args.size_gib,
            label=args.label,
            skip_paths=skip,
            serial=args.serial,
            zone=args.zone,
            builder_image=args.builder_image,
            keep_base=not args.no_base,
            clone_working=not args.no_clone,
            skip_inline_fsck=args.skip_inline_fsck,
            allow_inside_git=args.allow_inside_git,
        )
        print(f"[ext4] Ready: {out}")
        return 0

    if args.cmd == "provision":
        offer = _resolve_offer(args.offer)
        fw_dir = resolve_firmware_dir(args.firmware_dir)
        c_dir = (
            args.container_dir.expanduser().resolve()
            if args.container_dir is not None
            else resolve_containers_dir(None) / args.container_name
        )
        check_free_space(fw_dir, min_gib=args.min_free_gib)
        zip_path = download_firmware(
            offer, fw_dir, connections=args.connections, allow_inside_git=args.allow_inside_git
        )
        skip = () if args.include_llm else (DEFAULT_LLM_SKIP_PATH,)
        unpack_firmware(
            zip_path,
            c_dir,
            firmware_dir=fw_dir,
            skip_paths=skip,
            min_free_gib=max(args.min_free_gib - offer.size / (1024**3), 15.0),
            serial=args.serial,
            zone=args.zone,
            clean=args.clean,
            allow_inside_git=args.allow_inside_git,
        )
        report = verify_container(c_dir, expect_llm_skipped=not args.include_llm)
        print(json.dumps(report, indent=2))
        if not report["ok"]:
            return 1
        if args.delete_zip:
            zip_path.unlink(missing_ok=True)
            print(f"[provision] Deleted zip to reclaim disk space: {zip_path}")
        return 0

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
