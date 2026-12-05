#!/usr/bin/env bash
# run.sh FILE...: run every case four ways: the fbip checkout (F), the same under the sanitizer (S),
# origin/main (M) and origin/main under the sanitizer (MS). One line when all agree; otherwise the
# lines that differ. A case main refuses for lacking `set`... main has a pure reference `set`
# (added to the scratch copy of its prelude), so every case compares.
# "PRE" marks a sanitizer report that origin/main has too.
files=""
for f in "$@"; do case "$f" in --64) files="$files --64";; *) files="$files $(realpath "$f")";; esac; done
export B=$(cd "$(dirname "$0")" && pwd)
cd "$B/.."
nix-shell --run "uv run python $B/batch.py $files > $B/out.F 2>&1; uv run python $B/batch.py --san $files > $B/out.S 2>&1; uv run python $B/batch.py --main $files > $B/out.M 2>&1; uv run python $B/batch.py --main --san $files > $B/out.MS 2>&1"
python3 - <<'PY'
import os, re
read = lambda t: open(f"{os.environ['B']}/out.{t}").read().splitlines()
f, s, m, ms = read("F"), read("S"), read("M"), read("MS")
strip = lambda x: re.sub(r" mem=\d+MB", "", x)
for i in range(max(len(f), len(s), len(m), len(ms))):
    a, b, c, d = (strip(x[i]) if i < len(x) else "<missing>" for x in (f, s, m, ms))
    if a == b == c == d:
        print("  = " + a)
    elif a == c and b == d:
        print("PRE " + a + "   [sanitizer, on main too: " + b.split(": ", 1)[-1][:60] + "]")
    else:
        print("F  ! " + a)
        if b != a: print("S  ! " + b)
        if c != a: print("M  ! " + c)
        if d != c: print("MS ! " + d)
PY
