#!/bin/bash
# Resource use of an app and everything it starts. See scripts/measure.c.
# Usage: scripts/measure.sh <pid|app name> [seconds] [--csv file] [--interval ms]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="${VOICEINPUT_TOOLS_DIR:-$ROOT/.build-tools}"
BIN="$CACHE/measure"
if [[ ! -x "$BIN" || "$ROOT/scripts/measure.c" -nt "$BIN" ]]; then
    mkdir -p "$CACHE"
    clang -O2 -Wall -Wextra -o "$BIN.$$" "$ROOT/scripts/measure.c"
    mv "$BIN.$$" "$BIN"
fi
exec "$BIN" "$@"
