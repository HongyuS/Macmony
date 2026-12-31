#!/usr/bin/env python3
"""Dual-staging parity regression tests.

Parses BOTH rootfs staging implementations:
  1. Dev container stager: guest/runtime/stage_rootfs_inner.sh + guest/runtime/patch_musl.py
  2. In-VM maintenance stager: guest/kernel/maintenance/maint_core.cc

and verifies strict parity across pristine backup lists, staged config payloads,
virtual sysfs/input/USB nodes, pre-init exports, binary/driver installs, legacy
cleanup, upgrade-in-place preservation, and amend_init_msh_cfg / amend_hgm_policy
service and policy transformations.
"""

from __future__ import annotations

import ast
import json
import re
import sys
import unittest
from pathlib import Path


TESTS_DIR = Path(__file__).resolve().parent
RUNTIME_DIR = TESTS_DIR.parent
REPO_ROOT = RUNTIME_DIR.parent.parent

STAGE_SH_PATH = RUNTIME_DIR / "stage_rootfs_inner.sh"
STAGE_OUTER_SH_PATH = RUNTIME_DIR / "stage_rootfs.sh"
PACKAGE_SH_PATH = RUNTIME_DIR / "package_guest_runtime.sh"
PATCH_MUSL_PATH = RUNTIME_DIR / "patch_musl.py"
MAINT_CORE_PATH = REPO_ROOT / "guest" / "kernel" / "maintenance" / "maint_core.cc"
INIT_MSH_CFG_PATH = REPO_ROOT / "overlay" / "vendor_etc" / "init.msh.cfg"

sys.path.insert(0, str(RUNTIME_DIR))
import patch_musl as pm  # noqa: E402


# ---- C++ & Shell parsing helpers ----


def extract_cpp_block(src: str, anchor_pattern: str) -> str:
    """Extract the brace-delimited C++ block immediately following anchor_pattern."""
    m = re.search(anchor_pattern, src, flags=re.MULTILINE)
    if not m:
        raise AssertionError(f"C++ anchor not found: {anchor_pattern}")
    brace_start = src.find("{", m.end() - 1)
    if brace_start < 0:
        raise AssertionError(f"Opening '{{' not found after: {anchor_pattern}")

    depth = 0
    i = brace_start
    n = len(src)
    in_str = False
    in_char = False
    in_line_comment = False
    in_block_comment = False

    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
            i += 1
            continue
        if in_block_comment:
            if ch == "*" and nxt == "/":
                in_block_comment = False
                i += 2
                continue
            i += 1
            continue
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if in_char:
            if ch == "\\":
                i += 2
                continue
            if ch == "'":
                in_char = False
            i += 1
            continue

        if ch == "/" and nxt == "/":
            in_line_comment = True
            i += 2
            continue
        if ch == "/" and nxt == "*":
            in_block_comment = True
            i += 2
            continue
        if ch == '"':
            in_str = True
            i += 1
            continue
        if ch == "'":
            in_char = True
            i += 1
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return src[brace_start : i + 1]
        i += 1

    raise AssertionError(f"Unbalanced braces starting at: {anchor_pattern}")


def decode_cpp_string_literal(raw: str) -> str:
    """Decode one C++ string literal body (without surrounding quotes)."""
    out: list[str] = []
    i = 0
    n = len(raw)
    escapes = {
        "n": "\n",
        "r": "\r",
        "t": "\t",
        "\\": "\\",
        '"': '"',
        "'": "'",
        "0": "\0",
    }
    while i < n:
        if raw[i] == "\\" and i + 1 < n:
            nxt = raw[i + 1]
            if nxt in escapes:
                out.append(escapes[nxt])
                i += 2
                continue
        out.append(raw[i])
        i += 1
    return "".join(out)


def parse_cpp_string_list(expr: str) -> list[str]:
    """Lex C++ double-quoted string literals while skipping real // and /* */ comments."""
    items: list[str] = []
    i = 0
    n = len(expr)
    while i < n:
        ch = expr[i]
        nxt = expr[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            nl = expr.find("\n", i + 2)
            i = n if nl < 0 else nl + 1
            continue
        if ch == "/" and nxt == "*":
            end = expr.find("*/", i + 2)
            i = n if end < 0 else end + 2
            continue
        if ch == "'":
            i += 1
            while i < n:
                if expr[i] == "\\":
                    i += 2
                    continue
                if expr[i] == "'":
                    i += 1
                    break
                i += 1
            continue
        if ch == '"':
            i += 1
            start = i
            while i < n:
                if expr[i] == "\\":
                    i += 2
                    continue
                if expr[i] == '"':
                    items.append(decode_cpp_string_literal(expr[start:i]))
                    i += 1
                    break
                i += 1
            continue
        i += 1
    return items


def parse_cpp_concatenated_string(src: str, var_name: str) -> str:
    """Parse a C++ string_view/string constant initialized by adjacent string literals."""
    m = re.search(
        rf"\b{re.escape(var_name)}\s*=\s*(.*?);",
        src,
        flags=re.DOTALL,
    )
    if not m:
        raise AssertionError(f"C++ constant not found: {var_name}")
    parts = parse_cpp_string_list(m.group(1))
    if not parts:
        raise AssertionError(f"C++ constant had no string literals: {var_name}")
    return "".join(parts)


def decode_shell_printf_format(fmt: str) -> str:
    """Decode standard C backslash escapes in a shell printf format string."""
    return decode_cpp_string_literal(fmt)


def parse_shell_heredoc(src: str, target_path_regex: str) -> str:
    """Extract the exact body of a single-quoted heredoc targeting target_path_regex."""
    m = re.search(
        rf"cat\s*>{{1,2}}\s*{target_path_regex}\s*<<'([A-Za-z0-9_]+)'\n(.*?)\n\1\b",
        src,
        flags=re.DOTALL,
    )
    if not m:
        raise AssertionError(f"Shell heredoc not found for: {target_path_regex}")
    return m.group(2) + "\n"


def parse_shell_printf_file(src: str, target_path_regex: str) -> str:
    """Extract exact content written by `printf '...' > target` (supporting line continuation)."""
    m = re.search(
        rf"printf\s+'([^']*)'(?:\s*\\\n\s*|\s+)>\s*{target_path_regex}",
        src,
        flags=re.MULTILINE,
    )
    if not m:
        raise AssertionError(f"Shell printf redirect not found for: {target_path_regex}")
    return decode_shell_printf_format(m.group(1))


def parse_shell_word_list(src: str, pattern: str) -> list[str]:
    """Parse whitespace-separated tokens from a shell list, stripping backslash newlines."""
    m = re.search(pattern, src, flags=re.DOTALL)
    if not m:
        raise AssertionError(f"Shell list not found: {pattern}")
    body = re.sub(r"\\\n", " ", m.group(1))
    return [tok.strip('"').strip("'") for tok in body.split() if tok.strip()]


# ---- AST helpers for patch_musl.py ----


def extract_py_function_ast(src: str, func_name: str) -> ast.FunctionDef:
    tree = ast.parse(src)
    for node in tree.body:
        if isinstance(node, ast.FunctionDef) and node.name == func_name:
            return node
    raise AssertionError(f"Python function not found in patch_musl.py: {func_name}")


def extract_py_appended_services(func_ast: ast.FunctionDef) -> dict[str, dict]:
    """Extract constant service dicts appended in patch_musl.amend_init_msh_cfg."""
    services: dict[str, dict] = {}
    for node in ast.walk(func_ast):
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and node.func.attr == "append"
            and len(node.args) == 1
            and isinstance(node.args[0], ast.Dict)
        ):
            try:
                val = ast.literal_eval(node.args[0])
            except (ValueError, TypeError):
                continue
            if isinstance(val, dict) and isinstance(val.get("name"), str):
                services[val["name"]] = val
    return services


def extract_cpp_injected_services(func_body: str) -> dict[str, dict]:
    """Parse service JsonValue objects built inside maint_core.cc::amend_init_msh_cfg."""
    services: dict[str, dict] = {}
    for m in re.finditer(r'if\s*\(\s*!has_service\s*\(\s*services\s*,\s*"([^"]+)"\s*\)\s*\)\s*\{', func_body):
        svc_name = m.group(1)
        block = extract_cpp_block(func_body[m.start() :], r"\{")
        svc: dict[str, object] = {}

        # Optional local `auto perms = make_str_array({...});`
        perms_val: list[str] | None = None
        pm_match = re.search(r"auto\s+perms\s*=\s*make_str_array\s*\(\s*\{(.*?)\}\s*\);", block, flags=re.DOTALL)
        if pm_match:
            perms_val = parse_cpp_string_list(pm_match.group(1))

        # Parse `svc.set("key", ...);` statements
        for sm in re.finditer(r'svc\.set\(\s*"([^"]+)"\s*,\s*(.*?)\)\s*;', block, flags=re.DOTALL):
            key = sm.group(1)
            val_expr = sm.group(2).strip()
            if val_expr.startswith('"'):
                lits = parse_cpp_string_list(val_expr)
                svc[key] = "".join(lits)
            elif "make_str_array" in val_expr:
                arr_m = re.search(r"make_str_array\s*\(\s*\{(.*?)\}\s*\)", val_expr, flags=re.DOTALL)
                if not arr_m:
                    raise AssertionError(f"Failed to parse make_str_array for {svc_name}.{key}")
                svc[key] = parse_cpp_string_list(arr_m.group(1))
            elif val_expr in ("perms", "std::move(perms)"):
                if perms_val is None:
                    raise AssertionError(f"Referenced perms without definition in {svc_name}")
                svc[key] = list(perms_val)
            else:
                raise AssertionError(f"Unsupported svc.set value in {svc_name}.{key}: {val_expr}")

        services[svc_name] = svc
    return services


class DualStagingParityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.stage_sh = STAGE_SH_PATH.read_text(encoding="utf-8")
        cls.stage_outer_sh = STAGE_OUTER_SH_PATH.read_text(encoding="utf-8")
        cls.package_sh = PACKAGE_SH_PATH.read_text(encoding="utf-8")
        cls.patch_py = PATCH_MUSL_PATH.read_text(encoding="utf-8")
        cls.maint_cc = MAINT_CORE_PATH.read_text(encoding="utf-8")
        cls.init_cfg_text = INIT_MSH_CFG_PATH.read_text(encoding="utf-8")
        cls.cc_stage_fn = extract_cpp_block(cls.maint_cc, r"bool\s+stage_rootfs\s*\(")
        cls.cc_amend_init_fn = extract_cpp_block(cls.maint_cc, r"bool\s+amend_init_msh_cfg\s*\(")
        cls.cc_amend_hgm_fn = extract_cpp_block(cls.maint_cc, r"std::string\s+amend_hgm_policy\s*\(")
        cls.cc_amend_disk_fn = extract_cpp_block(cls.maint_cc, r"std::string\s+amend_disk_config\s*\(")

    def test_backup_orig_lists_strict_parity(self) -> None:
        # Shell: all literal `backup_orig "..."` calls (excluding dynamic "$rel")
        sh_backups = {
            m.group(1)
            for m in re.finditer(r'^\s*backup_orig\s+"([^"$]+)"', self.stage_sh, flags=re.MULTILINE)
        }
        # C++: initial loop initializer list + all literal `backup_orig("...")` calls in stage_rootfs()
        cc_loop = re.search(
            r"for\s*\(\s*const\s+char\*\s+rel\s*:\s*\{(.*?)\}\s*\)\s*\{\s*if\s*\(\s*!backup_orig\(rel\)",
            self.cc_stage_fn,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(cc_loop, "C++ backup_orig loop not found in stage_rootfs()")
        cc_backups = set(parse_cpp_string_list(cc_loop.group(1)))
        cc_backups.update(
            m.group(1)
            for m in re.finditer(r'backup_orig\(\s*"([^"]+)"\s*\)', self.cc_stage_fn)
        )

        self.assertGreaterEqual(len(sh_backups), 14)
        self.assertEqual(sh_backups, cc_backups)

        # Explicitly guard critical firmware backups required for safe re-staging and rollback
        for required in (
            "system/lib/ld-musl-aarch64.so.1",
            "system/lib64/libluminance_ext.z.so",
            "chip_prod/etc/init/hdf_devhost.cfg",
            "chip_prod/etc/init/CameraDaemon.cfg",
            "vendor/etc/audio/audio_policy_config.xml",
            "system/etc/init/resource_schedule_service.cfg",
            "sys_prod/etc/graphic/hgm_policy_config.xml",
            "system/etc/storage_daemon/disk_config",
            "system/etc/disk_manager/disk_config",
            "system/etc/drm/drm_plugin_lazyloding.cfg",
            "system/profile/activation_lock.json",
            "vendor/lib64/hw/vendorGnssAdapter.so",
            "sys_prod/etc/xml/compose_package_content.xml",
            "sys_prod/etc/window/resources/display_manager_config.xml",
        ):
            self.assertIn(required, sh_backups)

    def test_rootfs_symlinks_and_directories_parity(self) -> None:
        # Symlinks
        sh_links = {
            m.group(1): m.group(2)
            for m in re.finditer(r"^\s*ensure_link\s+(\S+)\s+(\S+)", self.stage_sh, flags=re.MULTILINE)
        }
        cc_links_block = extract_cpp_block(self.maint_cc, r"kRootfsSymlinks\s*=")
        cc_links = {
            decode_cpp_string_literal(m.group(1)): decode_cpp_string_literal(m.group(2))
            for m in re.finditer(r'\{\s*"([^"]+)"\s*,\s*"([^"]+)"\s*\}', cc_links_block)
        }
        self.assertGreaterEqual(len(sh_links), 6)
        self.assertEqual(sh_links, cc_links)

        # Standard runtime + overlay directories
        sh_dirs_1 = set(
            parse_shell_word_list(
                self.stage_sh,
                r'for\s+d\s+in\s+(.*?);\s*do\s+mkdir\s+-p\s+"\$ROOT/\$d"',
            )
        )
        sh_dirs_2_m = re.search(
            r"# 4\. Overlay vendor/etc configs.*?\nmkdir -p (.*?)\n\n",
            self.stage_sh,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(sh_dirs_2_m)
        sh_dirs_2 = {
            tok.removeprefix("$ROOT/")
            for tok in re.sub(r"\\\n", " ", sh_dirs_2_m.group(1)).replace('"', "").split()
            if tok.startswith("$ROOT/")
        }
        sh_dirs = sh_dirs_1 | sh_dirs_2

        cc_dirs = set(parse_cpp_string_list(extract_cpp_block(self.maint_cc, r"kRootfsDirs\s*=")))
        for m in re.finditer(
            r"for\s*\(\s*const\s+char\*\s+d\s*:\s*\{(.*?)\}\s*\)\s*\{\s*if\s*\(\s*!ensure_dirs\(root\s*/\s*d",
            self.cc_stage_fn,
            flags=re.DOTALL,
        ):
            cc_dirs.update(parse_cpp_string_list(m.group(1)))

        self.assertGreaterEqual(len(sh_dirs), 28)
        self.assertEqual(sh_dirs, cc_dirs)

    def test_config_payloads_exact_parity(self) -> None:
        # 1. sys_prod/etc/param/msh.para
        sh_msh_para = parse_shell_heredoc(self.stage_sh, r'"\$ROOT/sys_prod/etc/param/msh\.para"')
        cc_msh_para = parse_cpp_concatenated_string(self.cc_stage_fn, "kMshPara")
        self.assertIn("rosen.hardCursor.enabled=1\n", sh_msh_para)
        self.assertEqual(sh_msh_para, cc_msh_para)

        # 2. sys_prod/etc/oobe/oobe_page.json
        sh_oobe = parse_shell_printf_file(self.stage_sh, r'"\$ROOT/sys_prod/etc/oobe/oobe_page\.json"')
        cc_oobe = parse_cpp_concatenated_string(self.cc_stage_fn, "kOobePage")
        self.assertEqual(sh_oobe, cc_oobe)
        oobe_parsed = json.loads(sh_oobe)
        self.assertIsInstance(oobe_parsed, list)
        self.assertTrue(any(item.get("key") == "activation_lock" for item in oobe_parsed))

        # 3. system/etc/drm/drm_plugin_lazyloding.cfg (0644 in both)
        sh_drm = parse_shell_printf_file(
            self.stage_sh, r'"\$ROOT/system/etc/drm/drm_plugin_lazyloding\.cfg"'
        )
        cc_drm = parse_cpp_concatenated_string(self.cc_stage_fn, "kDrmLazyLoadCfg")
        self.assertEqual(sh_drm, cc_drm)
        self.assertEqual(sh_drm, '{"plugin_services":{"lazy_load_service":[]}}\n')
        drm_parsed = json.loads(sh_drm)
        self.assertEqual(drm_parsed, {"plugin_services": {"lazy_load_service": []}})
        self.assertRegex(
            self.stage_sh,
            r'chmod\s+0644\s+"\$ROOT/system/etc/drm/drm_plugin_lazyloding\.cfg"',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r'write_file_text\s*\(\s*root\s*/\s*"system"\s*/\s*"etc"\s*/\s*"drm"\s*/\s*"drm_plugin_lazyloding\.cfg"\s*,\s*kDrmLazyLoadCfg\s*,\s*0644\s*,',
        )

        # 3b. system/profile/activation_lock.json (0644 in both)
        sh_act = parse_shell_printf_file(
            self.stage_sh, r'"\$ROOT/system/profile/activation_lock\.json"'
        )
        cc_act = parse_cpp_concatenated_string(self.cc_stage_fn, "kActivationLockProfile")
        self.assertEqual(sh_act, cc_act)
        self.assertEqual(sh_act, '{"process":"activation_lock","systemability":[]}\n')
        self.assertEqual(json.loads(sh_act), {"process": "activation_lock", "systemability": []})
        self.assertRegex(
            self.stage_sh,
            r'chmod\s+0644\s+"\$ROOT/system/profile/activation_lock\.json"',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r'write_file_text\s*\(\s*root\s*/\s*"system"\s*/\s*"profile"\s*/\s*"activation_lock\.json"\s*,\s*kActivationLockProfile\s*,\s*0644\s*,',
        )

        # 4. vendor/etc/vulkan/icd.d/*.json sweep + vulkan_driver_v210.json (0644 in both)
        sh_icd = parse_shell_printf_file(
            self.stage_sh, r'"\$ROOT/vendor/etc/vulkan/icd\.d/vulkan_driver_v210\.json"'
        )
        cc_icd = parse_cpp_concatenated_string(self.cc_stage_fn, "kVkIcdJson")
        self.assertEqual(sh_icd, cc_icd)
        icd_parsed = json.loads(sh_icd)
        self.assertEqual(icd_parsed["ICD"]["library_path"], "/vendor/lib64/passthrough/vulkan.msh.so")
        self.assertRegex(
            self.stage_sh,
            r'backup_orig\s+"vendor/etc/vulkan/icd\.d/\$icd_base"',
        )
        self.assertRegex(
            self.stage_sh,
            r'if\s+\[\s+"\$icd_base"\s+!=\s+"vulkan_driver_v210\.json"\s+\];\s*then\s+rm\s+-f\s+"\$icd_json"',
        )
        self.assertRegex(
            self.stage_sh,
            r'chmod\s+0644\s+"\$ROOT/vendor/etc/vulkan/icd\.d/vulkan_driver_v210\.json"',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r'backup_orig\s*\(\s*"vendor/etc/vulkan/icd\.d/"\s*\+\s*name\s*\)',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r'if\s*\(\s*name\s*!=\s*"vulkan_driver_v210\.json"\s*\)\s*\{\s*::unlink\s*\(\s*\(\s*vk_icd_dir\s*/\s*name\s*\)\.c_str\(\)\s*\)',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r'write_file_text\s*\(\s*root\s*/\s*"vendor"\s*/\s*"etc"\s*/\s*"vulkan"\s*/\s*"icd\.d"\s*/\s*"vulkan_driver_v210\.json"\s*,\s*kVkIcdJson\s*,\s*0644\s*,',
        )

        # 5. storage_daemon & disk_manager disk_config targets and appended patterns
        sh_dc_targets = parse_shell_word_list(
            self.stage_sh, r"for\s+dc\s+in\s+(.*?);\s*do"
        )
        cc_dc_m = re.search(
            r"for\s*\(\s*const\s+char\*\s+dc\s*:\s*\{(.*?)\}\s*\)",
            self.cc_stage_fn,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(cc_dc_m)
        cc_dc_targets = parse_cpp_string_list(cc_dc_m.group(1))
        self.assertEqual(sh_dc_targets, cc_dc_targets)
        self.assertEqual(
            sh_dc_targets,
            ["system/etc/storage_daemon/disk_config", "system/etc/disk_manager/disk_config"],
        )

        sh_dc_patterns = parse_shell_heredoc(self.stage_sh, r'"\$ROOT/\$dc"').splitlines()
        cc_dc_patterns = [
            line.rstrip("\n")
            for line in parse_cpp_string_list(self.cc_amend_disk_fn)
            if line.startswith("sysPattern ")
        ]
        self.assertGreaterEqual(len(sh_dc_patterns), 2)
        self.assertEqual(sh_dc_patterns, cc_dc_patterns)

    def test_virtual_sysfs_power_net_input_usb_parity(self) -> None:
        # Power supply battery key/values
        sh_bat_m = re.search(
            r'for\s+kv\s+in\s+(.*?);\s*do\s+printf\s+\'%s\\n\'\s+"\$\{kv#\*:\}"\s+>\s+"\$ROOT/sys/class/power_supply/battery/',
            self.stage_sh,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(sh_bat_m)
        sh_bat = dict(
            item.split(":", 1)
            for item in re.findall(r'"([^"]+)"', sh_bat_m.group(1))
        )
        cc_bat_m = re.search(
            r'for\s*\(\s*const\s+auto&\s*\[k,\s*v\]\s*:\s*std::vector<std::pair<const\s+char\*,\s*const\s+char\*>>\{(.*?)\}\s*\)',
            self.cc_stage_fn,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(cc_bat_m)
        cc_bat = {
            m.group(1): m.group(2)
            for m in re.finditer(r'\{\s*"([^"]+)"\s*,\s*"([^"]+)"\s*\}', cc_bat_m.group(1))
        }
        self.assertGreaterEqual(len(sh_bat), 13)
        self.assertEqual(sh_bat, cc_bat)

        # Virtual net sysfs interfaces
        sh_net: dict[str, tuple[str, ...]] = {}
        for m in re.finditer(
            r'^\s*(lo|eth0|wlan0|rmnet0)\)\s+addr="([^"]+)";\s*mtu=(\d+);\s*st="([^"]+)";\s*tp=(\d+);\s*idx=(\d+);\s*fl="([^"]+)"',
            self.stage_sh,
            flags=re.MULTILINE,
        ):
            sh_net[m.group(1)] = m.groups()[1:]
        cc_net: dict[str, tuple[str, ...]] = {}
        for m in re.finditer(
            r'NetSpec\{\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"\s*\}',
            self.cc_stage_fn,
        ):
            cc_net[m.group(1)] = m.groups()[1:]
        self.assertEqual(set(sh_net.keys()), {"lo", "eth0", "wlan0", "rmnet0"})
        self.assertEqual(sh_net, cc_net)

        # Virtual input devices event0..4
        sh_inputs: dict[int, tuple[str, str]] = {}
        for m in re.finditer(
            r'^make_input_dev\s+(\d+)\s+"([^"]+)"\s+"\$\(printf\s+\'([^\']+)\'\)"',
            self.stage_sh,
            flags=re.MULTILINE,
        ):
            sh_inputs[int(m.group(1))] = (m.group(2), decode_shell_printf_format(m.group(3)))
        cc_inputs: dict[int, tuple[str, str]] = {}
        for m in re.finditer(
            r'InputSpec\{\s*(\d+)\s*,\s*"([^"]+)"\s*,\s*"((?:\\.|[^"\\])*)"\s*\}',
            self.cc_stage_fn,
        ):
            cc_inputs[int(m.group(1))] = (m.group(2), decode_cpp_string_literal(m.group(3)))
        self.assertEqual(set(sh_inputs.keys()), {0, 1, 2, 3, 4})
        self.assertEqual(sh_inputs, cc_inputs)

        # Virtual USB dual_role_pd port0 roles
        sh_usb_roles = {
            m.group(2): m.group(1)
            for m in re.finditer(
                r'printf\s+"([^"]+)"\s*>\s*"\$ROOT/sys/\$G2/([a-z_]+)"',
                self.stage_sh,
            )
        }
        cc_usb_roles = {
            m.group(1): m.group(2)
            for m in re.finditer(
                r'write_file_text\s*\(\s*g2\s*/\s*"([a-z_]+)"\s*,\s*"([^"]+)"',
                self.cc_stage_fn,
            )
        }
        self.assertEqual(
            sh_usb_roles,
            {
                "supported_modes": "ufp dfp",
                "mode": "dfp",
                "data_role": "host",
                "power_role": "source",
            },
        )
        self.assertEqual(sh_usb_roles, cc_usb_roles)

    def test_pre_init_exports_and_extra_masked_cfgs_parity(self) -> None:
        # Pre-init exports passed to amend-init-cfg / amend_init_msh_cfg
        sh_exports = [
            (m.group(1), "<VK_ICD>" if m.group(2) == "$VK_ICD" else ("<DISP_PORT>" if m.group(2) == "$DISP_PORT" else m.group(2)))
            for m in re.finditer(r'--export\s+"([A-Z0-9_]+)=([^"]+)"', self.stage_sh)
        ]
        cc_exp_m = re.search(
            r"amend_init_msh_cfg\s*\(\s*theirs_init_cfg\s*,\s*ours_init_cfg\s*,\s*\{(.*?)\}\s*,\s*amended_init_cfg",
            self.cc_stage_fn,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(cc_exp_m)
        cc_exports: list[tuple[str, str]] = []
        for m in re.finditer(r'\{\s*"([A-Z0-9_]+)"\s*,\s*([^}]+?)\s*\}', cc_exp_m.group(1)):
            key = m.group(1)
            raw_val = m.group(2).strip()
            if raw_val == "opts.vk_icd":
                val = "<VK_ICD>"
            elif raw_val == "opts.disp_port":
                val = "<DISP_PORT>"
            else:
                val = "".join(parse_cpp_string_list(raw_val))
            cc_exports.append((key, val))

        self.assertGreaterEqual(len(sh_exports), 7)
        self.assertEqual(sh_exports, cc_exports)

        # Both stagers pass rootfs directory so split hdf_devhost.cfg imports resolve relative to root
        self.assertRegex(
            self.stage_sh,
            r'patch_musl\.py\s+amend-init-cfg\s+\\\n(?:\s+--[^\n]+\\\n)*\s+--root\s+"\$ROOT"',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r'(?s)amend_init_msh_cfg\s*\(\s*theirs_init_cfg\s*,\s*ours_init_cfg\s*,.*?amended_init_cfg\s*,\s*err\s*,\s*root\s*\)',
        )

        # Extra hardcoded masked .cfg paths (beyond overlay/masked)
        sh_mask_m = re.search(
            r"for\s+f\s+in\s+\$\(grep\s+'\\\.cfg\$'\s+/repo/overlay/masked\)\s+(.*?);\s*do",
            self.stage_sh,
        )
        self.assertIsNotNone(sh_mask_m)
        sh_extra_masked = [tok.lstrip("/") for tok in sh_mask_m.group(1).split()]
        cc_extra_masked = re.findall(
            r'masked_cfgs\.emplace_back\("([^"]+)"\)',
            self.cc_stage_fn,
        )
        self.assertEqual(sh_extra_masked, cc_extra_masked)
        self.assertEqual(
            sh_extra_masked,
            ["chip_prod/etc/init/CameraDaemon.cfg", "chip_prod/etc/init/hdf_devhost.cfg"],
        )

    def test_staged_binaries_drivers_and_gnss_cleanup_parity(self) -> None:
        # Required vendor bins
        sh_req_m = re.search(
            r'cp\s+-f\s+((?:/stage/drivers/bin/\S+\s+)+)"\$ROOT/vendor/bin/"',
            self.stage_sh,
        )
        self.assertIsNotNone(sh_req_m)
        sh_req_bins = [Path(tok).name for tok in sh_req_m.group(1).split()]
        cc_req_m = re.search(
            r"for\s*\(\s*const\s+char\*\s+req_bin\s*:\s*\{(.*?)\}\s*\)",
            self.cc_stage_fn,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(cc_req_m)
        cc_req_bins = parse_cpp_string_list(cc_req_m.group(1))
        self.assertEqual(sh_req_bins, cc_req_bins)
        self.assertEqual(sh_req_bins, ["hdfload", "msh_zone", "msh_follow"])

        # Optional vendor bins
        sh_opt_bins: list[str] = []
        for name in ("venus_smoke", "zink_egl_smoke"):
            if re.search(rf'/stage/drivers/bin/{name}\s+"\$ROOT/vendor/bin/{name}"', self.stage_sh):
                sh_opt_bins.append(name)
        sh_opt_bins.extend(
            parse_shell_word_list(
                self.stage_sh,
                r"for\s+bin\s+in\s+(.*?);\s*do\s+if\s+\[\s+-f\s+\"/stage/drivers/bin/\$bin\"",
            )
        )
        cc_opt_m = re.search(
            r"for\s*\(\s*const\s+char\*\s+opt_bin\s*:\s*\{(.*?)\}\s*\)",
            self.cc_stage_fn,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(cc_opt_m)
        cc_opt_bins = parse_cpp_string_list(cc_opt_m.group(1))
        self.assertGreaterEqual(len(sh_opt_bins), 7)
        self.assertEqual(set(sh_opt_bins), set(cc_opt_bins))

        # Root-level daemons installed into $MNT/
        sh_root_bins = set(
            re.findall(r'cp\s+-f\s+/stage/drivers/bin/(\w+)\s+"\$MNT/\1"', self.stage_sh)
        )
        cc_root_m = re.search(
            r"for\s*\(\s*const\s+char\*\s+root_bin\s*:\s*\{(.*?)\}\s*\)",
            self.cc_stage_fn,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(cc_root_m)
        cc_root_bins = set(parse_cpp_string_list(cc_root_m.group(1)))
        self.assertEqual(sh_root_bins, {"macmony_inputd", "macmony_sideloadd"})
        self.assertEqual(sh_root_bins, cc_root_bins)

        # Chip HDI libraries (staging + packaging scripts)
        sh_chip_libs = set(re.findall(r"/stage/chip/out/([A-Za-z0-9_.-]+\.so)", self.stage_sh))
        cc_chip_libs = set(
            re.findall(r'payload_dir\s*/\s*"chip"\s*/\s*"out"\s*/\s*"([^"]+)"', self.cc_stage_fn)
        )
        expected_chip_libs = {
            "libpin_auth_interface_service_3.0.z.so",
            "libuser_auth_interface_service_4.1.z.so",
            "libuser_auth_tee.z.so",
            "libhuks_ca_hdi.z.so",
        }
        self.assertEqual(sh_chip_libs, expected_chip_libs)
        self.assertEqual(sh_chip_libs, cc_chip_libs)
        # Ensure outer stage_rootfs.sh and package_guest_runtime.sh also check/package all 4 chip libs
        for lib in expected_chip_libs:
            self.assertIn(f'$STAGE_DIR/chip/out/{lib}', self.stage_outer_sh)
            self.assertGreaterEqual(
                self.package_sh.count(f'$STAGE_DIR/chip/out/{lib}'),
                2,
                f"package_guest_runtime.sh must both check and copy {lib}",
            )

        # Firmware config amendment targets parity
        sh_amended_fw = set(
            re.findall(
                r'patch_musl\.py\s+amend-(?:audio|rss|hgm)\s+\\\n\s*--input\s+"\$ORIG/([^"]+)"\s*\\\n\s*--output\s+"\$ROOT/\1"',
                self.stage_sh,
            )
        )
        sh_amended_fw.update(
            re.findall(
                r'sed\s+[^\n]+"\$ORIG/([^"]+)"\s*\\\n\s*>\s*"\$ROOT/\1"',
                self.stage_sh,
            )
        )
        # Extract every root / ... path paired with amend_*() in maint_core.cc::stage_rootfs()
        cc_amended_fw: set[str] = set()
        for m in re.finditer(
            r"write_file_text\(\s*root\s*/\s*([^,]+),\s*amend_(?:audio_policy|resource_schedule|hgm_policy|compose_package_content|display_manager_config)\(",
            self.cc_stage_fn,
            flags=re.DOTALL,
        ):
            cc_amended_fw.add("/".join(re.findall(r'"([^"]+)"', m.group(1))))
        self.assertEqual(
            sh_amended_fw,
            {
                "vendor/etc/audio/audio_policy_config.xml",
                "system/etc/init/resource_schedule_service.cfg",
                "sys_prod/etc/graphic/hgm_policy_config.xml",
                "sys_prod/etc/xml/compose_package_content.xml",
                "sys_prod/etc/window/resources/display_manager_config.xml",
            },
        )
        self.assertEqual(sh_amended_fw, cc_amended_fw)

        # System/recovery library installs parity (libluminance_ext, libteec, libuser_auth_tee, libmsh_recovery)
        for lib_sh, lib_cc in (
            (
                r'"\$ROOT/system/lib64/libluminance_ext\.z\.so"',
                r'root\s*/\s*"system"\s*/\s*"lib64"\s*/\s*"libluminance_ext\.z\.so"',
            ),
            (
                r'"\$ROOT/system/lib64/ndk/libteec\.so"',
                r'root\s*/\s*"system"\s*/\s*"lib64"\s*/\s*"ndk"\s*/\s*"libteec\.so"',
            ),
            (
                r'"\$ROOT/system/lib64/ndk/libuser_auth_tee\.z\.so"',
                r'root\s*/\s*"system"\s*/\s*"lib64"\s*/\s*"ndk"\s*/\s*"libuser_auth_tee\.z\.so"',
            ),
            (
                r'"\$MNT/recovery/lib64/libmsh_recovery\.so"',
                r'mnt_dir\s*/\s*"recovery"\s*/\s*"lib64"\s*/\s*"libmsh_recovery\.so"',
            ),
        ):
            self.assertRegex(self.stage_sh, lib_sh)
            self.assertRegex(self.cc_stage_fn, lib_cc)
        self.assertRegex(
            self.stage_sh,
            r'chmod\s+0644\s+"\$ROOT/system/lib64/ndk/libuser_auth_tee\.z\.so"',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r'copy_file_with_mode\s*\(\s*payload_dir\s*/\s*"chip"\s*/\s*"out"\s*/\s*"libuser_auth_tee\.z\.so"\s*,\s*root\s*/\s*"system"\s*/\s*"lib64"\s*/\s*"ndk"\s*/\s*"libuser_auth_tee\.z\.so"\s*,\s*0644\s*,',
        )

        # Stale legacy /vendor/lib64/vendorGnssAdapter.so cleanup in BOTH paths
        self.assertRegex(
            self.stage_sh,
            r'rm\s+-f\s+"\$ROOT/vendor/lib64/vendorGnssAdapter\.so"',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r'::unlink\(\s*\(\s*root\s*/\s*"vendor"\s*/\s*"lib64"\s*/\s*"vendorGnssAdapter\.so"\s*\)\.c_str\(\)\s*\)',
        )

        # stage_rootfs_inner.sh verification summary must check hw/vendorGnssAdapter.so, not legacy top-level
        verify_idx = self.stage_sh.find("verification summary:")
        self.assertGreater(verify_idx, 0)
        verify_tail = self.stage_sh[verify_idx:]
        self.assertIn('"$ROOT/vendor/lib64/hw/vendorGnssAdapter.so"', verify_tail)
        self.assertNotIn('"$ROOT/vendor/lib64/vendorGnssAdapter.so"', verify_tail)

        # Both paths preserve existing dev/msh/zone and input0/size on in-place upgrade
        self.assertRegex(
            self.stage_sh,
            r'if\s+\[\s+"\$UPDATE_IN_PLACE"\s+!=\s+"1"\s+\]\s+\|\|\s+\[\s+!\s+-e\s+"\$ROOT/dev/msh/zone"\s+\]',
        )
        self.assertRegex(
            self.stage_sh,
            r'if\s+\[\s+"\$UPDATE_IN_PLACE"\s+!=\s+"1"\s+\]\s+\|\|\s+\[\s+!\s+-e\s+"\$ROOT/sys/devices/virtual/input/input0/size"\s+\]',
        )
        self.assertRegex(
            self.cc_stage_fn,
            r"if\s*\(\s*!opts\.upgrade_in_place\s*\|\|\s*!path_exists_no_follow\(zone_file\)\s*\)",
        )
        self.assertRegex(
            self.cc_stage_fn,
            r"if\s*\(\s*!opts\.upgrade_in_place\s*\|\|\s*!path_exists_no_follow\(input0_size\)\s*\)",
        )

    def test_amend_init_msh_cfg_and_hgm_policy_parity(self) -> None:
        # 1. Extra hosts imported from firmware hdf_devhost.cfg
        py_init_ast = extract_py_function_ast(self.patch_py, "amend_init_msh_cfg")
        py_extra_hosts: tuple[str, ...] | None = None
        for node in ast.walk(py_init_ast):
            if (
                isinstance(node, ast.For)
                and isinstance(node.target, ast.Name)
                and node.target.id == "extra_host"
            ):
                py_extra_hosts = tuple(ast.literal_eval(node.iter))
                break
        self.assertIsNotNone(py_extra_hosts)

        cc_extra_m = re.search(
            r"for\s*\(\s*const\s+char\*\s+extra_host\s*:\s*\{(.*?)\}\s*\)",
            self.cc_amend_init_fn,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(cc_extra_m)
        cc_extra_hosts = tuple(parse_cpp_string_list(cc_extra_m.group(1)))
        self.assertEqual(py_extra_hosts, ("usb_host", "codec_host"))
        self.assertEqual(py_extra_hosts, cc_extra_hosts)

        # 2. Injected service definitions (exact dict equality across Python AST and C++)
        py_svcs = extract_py_appended_services(py_init_ast)
        cc_svcs = extract_cpp_injected_services(self.cc_amend_init_fn)
        self.assertEqual(
            set(py_svcs.keys()),
            {"codec_host", "macmony_clipd", "macmony_pointerd", "macmony_sysd"},
        )
        self.assertEqual(py_svcs, cc_svcs)

        # 3. Boot-completed job command injection parity
        self.assertIn("start macmony_clipd", self.patch_py)
        self.assertIn('"start macmony_clipd"', self.cc_amend_init_fn)

        # 4. Both Python and C++ omit hdf_devhost services absent from non-empty firmware hdf_devhost.cfg,
        #    resolve split "import" entries, and trim hdf_devhost path arrays to 5 tokens.
        self.assertIn("if fw_by_name:", self.patch_py)
        self.assertIn("if (!fw_by_name.empty())", self.cc_amend_init_fn)
        self.assertIn('fw_doc.get("import")', self.patch_py)
        self.assertIn('fw_doc.find("import")', self.cc_amend_init_fn)
        self.assertIn('[:5]', self.patch_py)
        self.assertIn('arr.begin() + 5', self.cc_amend_init_fn)

        # 5. HGM policy scene list parity
        py_hgm_ast = extract_py_function_ast(self.patch_py, "amend_hgm_policy")
        py_scenes: tuple[str, ...] | None = None
        for node in ast.walk(py_hgm_ast):
            if (
                isinstance(node, ast.For)
                and isinstance(node.target, ast.Name)
                and node.target.id == "scene"
            ):
                py_scenes = tuple(ast.literal_eval(node.iter))
                break
        self.assertIsNotNone(py_scenes)
        cc_scenes_block = extract_cpp_block(self.cc_amend_hgm_fn, r"kScenes\[\]\s*=")
        cc_scenes = tuple(parse_cpp_string_list(cc_scenes_block))
        self.assertGreaterEqual(len(py_scenes), 10)
        self.assertEqual(py_scenes, cc_scenes)

    def test_overlay_init_msh_cfg_location_host_and_filtering(self) -> None:
        base = json.loads(self.init_cfg_text)
        services = base["services"]
        names = [s["name"] for s in services]
        # No duplicate service names
        self.assertEqual(len(names), len(set(names)))

        # No colliding hdf_devhost -i IDs in the base overlay
        host_ids: dict[str, str] = {}
        for svc in services:
            path = svc.get("path", [])
            if path and path[0].endswith("/hdf_devhost"):
                idx = path.index("-i")
                hid = path[idx + 1]
                self.assertNotIn(
                    hid,
                    host_ids,
                    f"hdf_devhost -i {hid} collision between {host_ids.get(hid)} and {svc['name']}",
                )
                host_ids[hid] = svc["name"]

        by_name = {s["name"]: s for s in services}
        self.assertIn("location_host", by_name)
        loc = by_name["location_host"]
        self.assertEqual(loc["path"], ["/vendor/bin/hdf_devhost", "-i", "18", "-n", "location_host"])
        self.assertEqual(loc["uid"], "location_host")
        self.assertEqual(loc["gid"], ["location_host", "system", "gps"])
        self.assertEqual(loc["secon"], "u:r:location_host:s0")

        # Behavioral check on the real overlay/vendor_etc/init.msh.cfg:
        # (a) MateBook Pro firmware with location_host -i 19 -> synced to -i 19
        fw_with_loc = json.dumps({
            "services": [
                {"name": "power_host", "path": ["/vendor/bin/hdf_devhost", "-i", "3", "-n", "power_host"]},
                {"name": "composer_host", "path": ["/vendor/bin/hdf_devhost", "-i", "9", "-n", "composer_host"]},
                {"name": "location_host", "path": ["/vendor/bin/hdf_devhost", "-i", "19", "-n", "location_host"]},
                {"name": "dcamera_host", "path": ["/vendor/bin/hdf_devhost", "-i", "22", "-n", "dcamera_host"]},
                {"name": "usb_host", "path": ["/vendor/bin/hdf_devhost", "-i", "7", "-n", "usb_host"]},
                {"name": "codec_host", "path": ["/vendor/bin/hdf_devhost", "-i", "24", "-n", "codec_host"]},
            ]
        })
        out_with = json.loads(pm.amend_init_msh_cfg(fw_with_loc, self.init_cfg_text))
        out_with_by_name = {s["name"]: s for s in out_with["services"]}
        self.assertEqual(
            out_with_by_name["location_host"]["path"],
            ["/vendor/bin/hdf_devhost", "-i", "19", "-n", "location_host"],
        )
        self.assertEqual(
            out_with_by_name["dcamera_host"]["path"],
            ["/vendor/bin/hdf_devhost", "-i", "22", "-n", "dcamera_host"],
        )
        # Non-devhost services remain intact
        self.assertIn("msh_zone", out_with_by_name)
        self.assertIn("msh_cameras", out_with_by_name)

        # (b) Firmware without location_host -> omitted cleanly
        fw_without_loc = json.dumps({
            "services": [
                {"name": "power_host", "path": ["/vendor/bin/hdf_devhost", "-i", "3", "-n", "power_host"]},
                {"name": "composer_host", "path": ["/vendor/bin/hdf_devhost", "-i", "9", "-n", "composer_host"]},
            ]
        })
        out_without = json.loads(pm.amend_init_msh_cfg(fw_without_loc, self.init_cfg_text))
        out_without_by_name = {s["name"]: s for s in out_without["services"]}
        self.assertNotIn("location_host", out_without_by_name)
        self.assertEqual(out_without_by_name["composer_host"]["path"][2], "9")
        self.assertIn("msh_zone", out_without_by_name)


if __name__ == "__main__":
    unittest.main()
