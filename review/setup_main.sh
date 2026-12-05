#!/usr/bin/env bash
# Extract origin/main's sources beside this file, and give its prelude a pure reference `set`,
# so that `batch.py --main` can run every case on main for comparison.
set -euo pipefail
B=$(cd "$(dirname "$0")" && pwd)
rm -rf "$B/main" && mkdir -p "$B/main"
git -C "$B/.." archive origin/main src tests | tar -x -C "$B/main"
{ echo; cat "$B/reference_set.snail"; } >> "$B/main/src/common/prelude.snail"
