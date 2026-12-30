#!/usr/bin/env python3
"""HarmonyOS PC device identity and kernel command line builder.

Mirrors the identity rules in shared/src/commonMain/kotlin/Identity.kt so host
provisioning scripts and VM launchers produce identical parameters without
requiring a JVM runtime.
"""
from __future__ import annotations

import argparse
import json
import re
import secrets
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Mapping, Sequence

# Characters used for synthetic serial numbers (omits I and O to avoid visual ambiguity).
SERIAL_ALPHABET = "0123456789ABCDEFGHJKLMNPQRSTUVWXYZ"
SERIAL_PREFIX = "DRMY"
SERIAL_RANDOM_LEN = 12

# Default base cmdline matching overlay/cmdline.
DEFAULT_BASE_CMDLINE = (
    "ohos.boot.hardware=msh "
    "ohos.boot.sn=0 "
    "ohos.boot.mode=normal "
    "ohos.boot.reboot_reason=AP_S_COLDBOOT "
    "ohos.boot.root_package=true "
    "ohos.boot.msh_zone=UTC"
)

# Keys managed by build_cmdline(), stripped before re-appending in canonical order.
MANAGED_CMDLINE_KEYS = frozenset(
    {
        "devmodel",
        "certifiedModel",
        "vendorcountry",
        "oemSn",
        "ohos.boot.sn",
        "ohos.boot.msh_zone",
        "quiet",
    }
)

# HarmonyOS init parses /proc/cmdline values up to the following ASCII space.
# If a parameter sits at the end of the line (followed immediately by '\n'),
# init treats the newline as part of the value and rejects it. Appending a
# non-HarmonyOS sentinel token ('quiet') guarantees every HarmonyOS key=value
# token is followed by a trailing space even after a Linux kernel trims
# trailing whitespace from boot_command_line.
CMDLINE_SENTINEL = "quiet"

GLASS_PARAM = "const.hds.immersive_material_level"
DEVICETYPE_PARAM = "const.product.devicetype"


@dataclass(frozen=True)
class IdentityField:
    key: str
    params: tuple[str, ...]
    max_len: int
    pattern: re.Pattern[str]


_WORDS_RE = re.compile(r"^[\w ()+\-_./&']+$", re.UNICODE)
_CODE_RE = re.compile(r"^[A-Za-z0-9._\-]+$")
_SERIAL_RE = re.compile(r"^[A-Z0-9]{6,32}$")

IDENTITY_FIELDS: tuple[IdentityField, ...] = (
    IdentityField("device.name", ("const.product.name", "const.product.marketname"), 60, _WORDS_RE),
    IdentityField("device.model", ("const.product.model",), 40, _CODE_RE),
    IdentityField("device.brand", ("const.product.brand",), 30, _WORDS_RE),
    IdentityField("device.maker", ("const.product.manufacturer",), 30, _WORDS_RE),
    IdentityField("device.hardware", ("const.product.hardwareversion",), 40, _CODE_RE),
    IdentityField("device.serial", ("ohos.boot.sn",), 32, _SERIAL_RE),
)

_FIELD_BY_KEY = {f.key: f for f in IDENTITY_FIELDS}

# Known MateBook Pro HarmonyOS 7 PC defaults.
MATEBOOK_PRO_DEFAULTS = {
    "variant": "HAD-W24",
    "certified_model": "HAD-W24",
    "vendorcountry": "hw/cn",
    "devicetype": "2in1",
    "kind": "pc",
}


def generate_serial() -> str:
    """Generate a synthetic 16-character serial number (DRMY + 12 random chars)."""
    suffix = "".join(secrets.choice(SERIAL_ALPHABET) for _ in range(SERIAL_RANDOM_LEN))
    return f"{SERIAL_PREFIX}{suffix}"


def validate_field(key: str, value: str) -> bool:
    """Return True if value is valid for the given identity field key."""
    field = _FIELD_BY_KEY.get(key)
    if field is None:
        return False
    if not value:
        return True
    if "\n" in value or "\r" in value:
        return False
    return len(value) <= field.max_len and field.pattern.fullmatch(value) is not None


def parse_para_text(text: str) -> dict[str, str]:
    """Parse OpenHarmony .para key=value lines, stripping surrounding quotes."""
    result: dict[str, str] = {}
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        result[k.strip()] = v.strip().strip('"')
    return result


def detect_devicetype(root: Path) -> str:
    """Read const.product.devicetype from firmware .para files in load order."""
    search_dirs = (
        "sys_prod/etc/param",
        "system/etc/param",
        "vendor/etc/param",
        "chip_prod/etc/param",
    )
    for rel in search_dirs:
        param_dir = root / rel
        if not param_dir.is_dir():
            continue
        for para_file in sorted(param_dir.glob("*.para")):
            try:
                text = para_file.read_text(encoding="utf-8", errors="ignore")
            except OSError:
                continue
            params = parse_para_text(text)
            dt = params.get(DEVICETYPE_PARAM)
            if dt:
                return dt
    return ""


def detect_kind(root: Path) -> str:
    """Return 'pc' when const.product.devicetype is '2in1', else 'phone'."""
    return "pc" if detect_devicetype(root) == "2in1" else "phone"


def discover_variants(root: Path) -> dict[str, str]:
    """Return {variant_name: hw_defaults.para_text} under sys_prod/variant/hw_oem/."""
    oem_dir = root / "sys_prod" / "variant" / "hw_oem"
    if not oem_dir.is_dir():
        return {}
    variants: dict[str, str] = {}
    for entry in sorted(oem_dir.iterdir()):
        if not entry.is_dir() or entry.name == "factory":
            continue
        para = entry / "etc" / "param" / "hw_defaults.para"
        if para.is_file():
            variants[entry.name] = para.read_text(encoding="utf-8", errors="ignore")
    return variants


def resolve_variant(
    variants: Mapping[str, str],
    device_model: str = "",
    firmware_model: str = "",
) -> str:
    """Select the active OEM variant matching Identity.variant()."""
    for candidate in (device_model, firmware_model):
        if candidate and candidate in variants:
            return candidate
    names = sorted(variants.keys())
    if firmware_model:
        target = firmware_model.removeprefix("HUAWEI ")
        for name in names:
            params = parse_para_text(variants[name])
            prod_name = params.get("const.product.name") or params.get("const.product.marketname") or ""
            if prod_name.removeprefix("HUAWEI ") == target:
                return name
    return names[0] if names else ""


def detect_vendorcountry(root: Path) -> str:
    """Detect vendorcountry from cust/ directory layout (e.g. 'hw/cn')."""
    cust = root / "cust"
    if (cust / "hw" / "cn").is_dir():
        return "hw/cn"
    if cust.is_dir():
        for vendor_dir in sorted(cust.iterdir()):
            if not vendor_dir.is_dir():
                continue
            for country_dir in sorted(vendor_dir.iterdir()):
                if country_dir.is_dir():
                    return f"{vendor_dir.name}/{country_dir.name}"
    return ""


def build_cmdline(
    original: str = DEFAULT_BASE_CMDLINE,
    *,
    serial: str = "",
    zone: str = "UTC",
    variant: str = MATEBOOK_PRO_DEFAULTS["variant"],
    certified_model: str = "",
    country: str = MATEBOOK_PRO_DEFAULTS["vendorcountry"],
    extra_tokens: Sequence[str] = (),
) -> str:
    """Build a HarmonyOS /proc/cmdline string following Droidmony's trailing-space rule.

    Every HarmonyOS parameter (devmodel, certifiedModel, vendorcountry, oemSn,
    ohos.boot.msh_zone, ohos.boot.sn) is followed by a single ASCII space and
    terminated by the trailing sentinel token 'quiet' before '\\n'.
    """
    if serial and not validate_field("device.serial", serial):
        raise ValueError(f"Invalid serial number: {serial!r} (expected 6-32 uppercase alphanumeric chars)")
    if variant and not validate_field("device.model", variant):
        raise ValueError(f"Invalid variant/devmodel: {variant!r}")
    cert = certified_model or variant
    if cert and not validate_field("device.model", cert):
        raise ValueError(f"Invalid certifiedModel: {cert!r}")

    rest = [
        tok
        for tok in original.strip().split()
        if tok and tok.split("=", 1)[0] not in MANAGED_CMDLINE_KEYS
    ]
    out: list[str] = list(rest)
    for tok in extra_tokens:
        t = tok.strip()
        if t and t.split("=", 1)[0] not in MANAGED_CMDLINE_KEYS:
            out.append(t)

    if variant:
        out.append(f"devmodel={variant}")
        out.append(f"certifiedModel={cert}")
    if country:
        out.append(f"vendorcountry={country}")
    if serial:
        out.append(f"oemSn={serial}")
    if zone:
        out.append(f"ohos.boot.msh_zone={zone}")
    out.append(f"ohos.boot.sn={serial if serial else '0'}")
    out.append(CMDLINE_SENTINEL)
    return " ".join(out) + "\n"


def validate_cmdline(cmdline: str, *, require_variant: str = "") -> list[str]:
    """Validate a HarmonyOS cmdline string and return a list of problems (empty if valid)."""
    problems: list[str] = []
    if not cmdline:
        return ["cmdline is empty"]
    if not cmdline.endswith("\n"):
        problems.append("cmdline must end with a newline ('\\n')")
    line = cmdline.rstrip("\n")
    if "\n" in line or "\r" in line:
        problems.append("cmdline must be a single line")
    tokens = line.split(" ")
    if not tokens or any(t == "" for t in tokens):
        problems.append("cmdline contains empty or consecutive space tokens")
    else:
        last_tok = tokens[-1]
        if "=" in last_tok or last_tok != CMDLINE_SENTINEL:
            problems.append(
                f"trailing token must be non-HarmonyOS sentinel '{CMDLINE_SENTINEL}' so every "
                f"key=value ends with a space (got {last_tok!r})"
            )

    kv: dict[str, str] = {}
    for tok in tokens:
        if "=" in tok:
            k, v = tok.split("=", 1)
            kv[k] = v

    for req_key in ("devmodel", "certifiedModel", "vendorcountry", "oemSn", "ohos.boot.sn"):
        if not kv.get(req_key):
            problems.append(f"missing required cmdline parameter '{req_key}'")
        else:
            # Verify this exact key=value is followed by an ASCII space in the raw line.
            needle = f"{req_key}={kv[req_key]} "
            if needle not in line:
                problems.append(f"parameter '{req_key}' is not terminated by a trailing ASCII space")

    if kv.get("oemSn") and kv.get("ohos.boot.sn") and kv["oemSn"] != kv["ohos.boot.sn"]:
        problems.append(f"oemSn ({kv['oemSn']}) does not match ohos.boot.sn ({kv['ohos.boot.sn']})")
    if require_variant and kv.get("devmodel") != require_variant:
        problems.append(f"devmodel={kv.get('devmodel')!r}, expected {require_variant!r}")

    return problems


def build_dsl_params(
    firmware_para_text: str = "",
    *,
    overrides: Mapping[str, str] | None = None,
    glass_level: str = "0",
    extra_const_params: Sequence[tuple[str, str]] = (),
) -> str:
    """Build /proc/dsmm/dsl override lines matching Identity.first()."""
    overrides = overrides or {}
    want: dict[str, str] = {}
    for field in IDENTITY_FIELDS:
        if field.key == "device.serial":
            continue
        val = overrides.get(field.key, "")
        if val:
            if not validate_field(field.key, val):
                raise ValueError(f"Invalid value for {field.key}: {val!r}")
            for param in field.params:
                want[param] = val

    firmware_keys = set(parse_para_text(firmware_para_text).keys())
    if GLASS_PARAM in firmware_keys and glass_level in ("0", "1", "2"):
        want[GLASS_PARAM] = glass_level

    for k, v in extra_const_params:
        if k.startswith("const."):
            want[k] = v

    return "".join(f"{k}={v}\n" for k, v in want.items())


def resolve_container_identity(
    container_dir: Path,
    *,
    serial: str = "",
    zone: str = "UTC",
    variant_override: str = "",
    country_override: str = "",
    base_cmdline: str = DEFAULT_BASE_CMDLINE,
) -> dict[str, object]:
    """Inspect an unpacked container root and build its verified identity metadata + cmdline."""
    root = container_dir / "root"
    variants = discover_variants(root)
    devicetype = detect_devicetype(root) or MATEBOOK_PRO_DEFAULTS["devicetype"]
    kind = "pc" if devicetype == "2in1" else "phone"

    variant = variant_override or resolve_variant(variants, firmware_model=MATEBOOK_PRO_DEFAULTS["variant"])
    if not variant:
        variant = MATEBOOK_PRO_DEFAULTS["variant"]
    country = country_override or detect_vendorcountry(root) or MATEBOOK_PRO_DEFAULTS["vendorcountry"]
    sn = serial or generate_serial()

    hw_defaults = (root / "sys_prod" / "etc" / "param" / "hw_defaults.para")
    fw_para_text = (variants.get(variant, "") + "\n" + (hw_defaults.read_text(encoding="utf-8", errors="ignore") if hw_defaults.is_file() else ""))
    fw_params = parse_para_text(fw_para_text)

    cmdline = build_cmdline(
        base_cmdline,
        serial=sn,
        zone=zone,
        variant=variant,
        certified_model=variant,
        country=country,
    )
    problems = validate_cmdline(cmdline, require_variant=variant)
    if problems:
        raise ValueError("Generated invalid cmdline: " + "; ".join(problems))

    dsl = build_dsl_params(
        fw_para_text,
        extra_const_params=[(DEVICETYPE_PARAM, devicetype)],
    )

    return {
        "kind": kind,
        "devicetype": devicetype,
        "devmodel": variant,
        "certifiedModel": variant,
        "vendorcountry": country,
        "oemSn": sn,
        "ohos.boot.sn": sn,
        "ohos.boot.msh_zone": zone,
        "available_variants": sorted(variants.keys()),
        "product_name": fw_params.get("const.product.name", ""),
        "product_marketname": fw_params.get("const.product.marketname", ""),
        "product_brand": fw_params.get("const.product.brand", ""),
        "product_manufacturer": fw_params.get("const.product.manufacturer", ""),
        "cmdline": cmdline,
        "cmdline_single_line": cmdline.rstrip("\n"),
        "dsl_params": dsl,
    }


def write_container_identity(
    container_dir: Path,
    identity: Mapping[str, object],
) -> None:
    """Write identity.json, cmdline, .fake/proc/cmdline, and .fake/proc/dsmm/dsl."""
    root = container_dir / "root"
    fake_proc = root / ".fake" / "proc"
    fake_dsmm = fake_proc / "dsmm"
    fake_dsmm.mkdir(parents=True, exist_ok=True)

    cmdline = str(identity["cmdline"])
    dsl = str(identity["dsl_params"])

    (container_dir / "cmdline").write_text(cmdline, encoding="utf-8")
    (fake_proc / "cmdline").write_text(cmdline, encoding="utf-8")
    (fake_dsmm / "dsl").write_text(dsl, encoding="utf-8")
    (container_dir / "identity.json").write_text(
        json.dumps(identity, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate and validate HarmonyOS PC (HAD-W24) identity and kernel cmdline.",
    )
    parser.add_argument("--container", type=Path, default=None, help="Unpacked container directory (contains root/)")
    parser.add_argument("--variant", default="", help="Override devmodel / certifiedModel (default: detected or HAD-W24)")
    parser.add_argument("--country", default="", help="Override vendorcountry (default: detected or hw/cn)")
    parser.add_argument("--serial", default="", help="Use an explicit serial number (default: preserve existing or generate DRMY...)")
    parser.add_argument("--zone", default="UTC", help="IANA timezone for ohos.boot.msh_zone (default: UTC)")
    parser.add_argument("--base-cmdline", default=DEFAULT_BASE_CMDLINE, help="Base cmdline tokens before identity params")
    parser.add_argument("--write", action="store_true", help="Write identity.json, cmdline, and .fake/proc/* into --container")
    parser.add_argument("--json", action="store_true", help="Print identity metadata as JSON")
    args = parser.parse_args(argv)

    serial = args.serial
    if not serial and args.container is not None:
        existing = args.container / "identity.json"
        if existing.is_file():
            try:
                prev = json.loads(existing.read_text(encoding="utf-8"))
                prev_sn = str(prev.get("oemSn", ""))
                if prev_sn and validate_field("device.serial", prev_sn):
                    serial = prev_sn
            except (OSError, ValueError):
                pass

    if args.container is not None:
        identity = resolve_container_identity(
            args.container,
            serial=serial,
            zone=args.zone,
            variant_override=args.variant,
            country_override=args.country,
            base_cmdline=args.base_cmdline,
        )
        if args.write:
            write_container_identity(args.container, identity)
    else:
        variant = args.variant or MATEBOOK_PRO_DEFAULTS["variant"]
        country = args.country or MATEBOOK_PRO_DEFAULTS["vendorcountry"]
        sn = serial or generate_serial()
        cmdline = build_cmdline(
            args.base_cmdline,
            serial=sn,
            zone=args.zone,
            variant=variant,
            certified_model=variant,
            country=country,
        )
        identity = {
            "kind": MATEBOOK_PRO_DEFAULTS["kind"],
            "devicetype": MATEBOOK_PRO_DEFAULTS["devicetype"],
            "devmodel": variant,
            "certifiedModel": variant,
            "vendorcountry": country,
            "oemSn": sn,
            "ohos.boot.sn": sn,
            "ohos.boot.msh_zone": args.zone,
            "cmdline": cmdline,
            "cmdline_single_line": cmdline.rstrip("\n"),
            "dsl_params": f"{DEVICETYPE_PARAM}={MATEBOOK_PRO_DEFAULTS['devicetype']}\n",
        }

    if args.json:
        print(json.dumps(identity, indent=2, sort_keys=True))
    else:
        sys.stdout.write(str(identity["cmdline"]))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
