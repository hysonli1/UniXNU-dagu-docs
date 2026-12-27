#!/bin/bash
set -euo pipefail
DEV_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
echo "[note] moved to scripts/build/$(basename "$0")" >&2
exec "$DEV_ROOT/scripts/build/$(basename "$0")" "$@"
