#!/usr/bin/env bash
# Reuse the original and confirmation recordings, or regenerate them from their pinned inputs.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
data=$(realpath -m "${1:-build/straight-walks}")
run=$(realpath -m "${2:-build/tracking-first}")
if [[ ! -x "$data/venv/bin/python" || ! -f "$data/final/fit-world.bin" || ! -f "$data/confirmation/test-world.bin" ]]; then
  bash benches/iygtw/kimodo/reproduce-straight.sh "$data" "${3:-$data/sources}"
fi
manifest="$PWD/benches/iygtw/kimodo"
awk '$2 ~ /^data\/.*\.bin$/ || $2 ~ /^final\/(contacts|.*-local|.*-world)\.bin$/ || $2 == "confirmation-data/test.bin"' "$manifest/straight.sha256" |
  (cd "$data" && sha256sum --check)
nix-shell --run './snail-scheme build --target node benches/iygtw/straight-track.scm && ./snail-scheme build --target node benches/iygtw/train-joystick.scm && ./snail-scheme build --target node benches/iygtw/residual-adam.scm'
node_path=$(nix-shell --run 'command -v node')
export PATH="$(dirname "$node_path"):$PATH"
export PYTHONDONTWRITEBYTECODE=1 OPENBLAS_NUM_THREADS=1
"$data/venv/bin/python" tests/iygtw-straight.py
"$data/venv/bin/python" benches/iygtw/tracking-first.py "$data" "$run"
(cd "$run" && sha256sum --check "$manifest/tracking-first.sha256")
cmp "$run/reference-only-23/model-32.bin" benches/iygtw/reference-only-actor.bin
cmp "$run/tracking-first-89/model-64.bin" benches/iygtw/tracking-first-actor.bin
