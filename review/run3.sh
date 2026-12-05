#!/usr/bin/env bash
# run3.sh FILE...: three ways (F: fbip, S: fbip under the lenient sanitizer --san2, M: origin/main),
# printing only the cases that differ.
files=""
for f in "$@"; do case "$f" in --64) files="$files --64";; *) files="$files $(realpath "$f")";; esac; done
export B=$(cd "$(dirname "$0")" && pwd)
cd "$B/.."
nix-shell --run "uv run python $B/batch.py $files > $B/out.F 2>&1 & uv run python $B/batch.py --san2 $files > $B/out.S 2>&1 & uv run python $B/batch.py --main $files > $B/out.M 2>&1 & wait"
python3 - <<'PY'
import os, re
read = lambda t: open(f"{os.environ['B']}/out.{t}").read().splitlines()
f, s, m = read("F"), read("S"), read("M")
strip = lambda x: re.sub(r" mem=\d+MB", "", x)
bad = 0
for i in range(max(len(f), len(s), len(m))):
    a, b, c = (strip(x[i]) if i < len(x) else "<missing>" for x in (f, s, m))
    if not (a == b == c):
        bad += 1
        print("F ! " + a[:200])
        if b != a: print("S ! " + b[:200])
        if c != a: print("M ! " + c[:200])
print(f"{bad} of {len(f)} differ")
PY
