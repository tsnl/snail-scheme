#!/usr/bin/env bash
# Reuse the two packed straight-walk splits, or rebuild them from the pinned sources.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
data=$(realpath -m "${1:-build/straight-walks}")
run=$(realpath -m "${2:-build/terrain-walking}")
if [[ ! -x "$data/venv/bin/python" || ! -f "$data/data/test.bin" || ! -f "$data/data/validation.bin" ]]; then
  bash benches/iygtw/kimodo/reproduce-straight.sh "$data" "${3:-$data/sources}"
fi
manifest="$PWD/benches/iygtw/kimodo"
awk '$2 == "data/test.bin" || $2 == "data/validation.bin"' "$manifest/straight.sha256" |
  (cd "$data" && sha256sum --check)
nix-shell --run './snail-scheme build --target node benches/iygtw/train-joystick.scm && ./snail-scheme build --target node benches/iygtw/residual-adam.scm'
node_path=$(nix-shell --run 'command -v node')
export PATH="$(dirname "$node_path"):$PATH"
export PYTHONDONTWRITEBYTECODE=1 OPENBLAS_NUM_THREADS=1
"$data/venv/bin/python" benches/iygtw/terrain-joystick.py "$data" "$run"
(cd "$run" && sha256sum --check "$manifest/terrain.sha256")
