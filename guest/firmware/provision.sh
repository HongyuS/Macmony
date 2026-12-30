#!/usr/bin/env sh
# Host provisioning wrapper for MateBook Pro HarmonyOS 7 PC (HAD-W24) firmware.
# Uses MACMONY_DATA_DIR / MACMONY_FIRMWARE_DIR / MACMONY_CONTAINERS_DIR when set
# (or falls back to XDG_DATA_HOME/macmony / ~/.local/share/macmony).
set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec python3 "$SCRIPT_DIR/provision.py" "$@"
