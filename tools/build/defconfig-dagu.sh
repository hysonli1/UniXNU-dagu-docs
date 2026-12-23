#!/bin/bash
# Regenerate .config from the dagu defconfig and record the inputs it came from.
#
# `unixnu build` only *reads* .config; nothing regenerates it. Editing
# configs/dagu_defconfig or the config_fragments list and rebuilding therefore
# kept using the previous configuration, silently. This wrapper is the only
# supported way to refresh it: it runs defconfig and then records the sha256 of
# every input next to .config, so build-all.sh can refuse to compile against a
# .config whose inputs changed.
#
# Usage: _work/tools/build/defconfig-dagu.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEV_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
PROJECT_ROOT="$(dirname "$DEV_ROOT")"
UX_ROOT="$PROJECT_ROOT/UniXNU"

# === 板级标识（board.toml 唯一真源；BOARD_NAME / OS_PROFILE 可覆盖）===
BOARD_TOML="${BOARD_TOML:-$DEV_ROOT/board.toml}"
board_field() {
    python3 - "$BOARD_TOML" "$1" <<'PY'
import sys
import tomllib

path, key = sys.argv[1], sys.argv[2]
try:
    with open(path, 'rb') as handle:
        board = tomllib.load(handle).get('board', {})
except FileNotFoundError:
    raise SystemExit(f'board.toml not found: {path}')
value = board.get(key)
if not value:
    raise SystemExit(f'{path}: [board].{key} is missing')
print(value)
PY
}
BOARD_NAME="${BOARD_NAME:-$(board_field name)}"
OS_PROFILE="${OS_PROFILE:-$(board_field os_profile)}"
export UNIXNU_OUT="${UNIXNU_OUT:-$DEV_ROOT/out}"
OUT="${DEVICE_DIR:-$UNIXNU_OUT/$BOARD_NAME/$OS_PROFILE/$BOARD_NAME}"
export UNIXNU_PROBE_CAVE_BASE="${UNIXNU_PROBE_CAVE_BASE:-0xFFFFFFF0073F92D8}"
export PATH="$HOME/llvm-env/bin:$HOME/.local/bin:$HOME/bin:$HOME/Library/Python/3.12/bin:$PATH"

[ -d "$UX_ROOT" ] || { echo "missing UniXNU checkout: $UX_ROOT" >&2; exit 1; }
cd "$UX_ROOT"
echo "== defconfig =="
python3 ./unixnu defconfig dagu_defconfig -D ../UniXNU-dagu --config "$DEV_ROOT/unixnu.local.toml"
python3 "$SCRIPT_DIR/config-freshness.py" --device "$DEV_ROOT" --out "$OUT" --write
