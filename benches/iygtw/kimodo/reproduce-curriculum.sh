#!/usr/bin/env bash
# Reuse a prepared straight-walk corpus or regenerate it on the pinned NVIDIA environment.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
data=$(realpath -m "${1:-build/straight-walks}")
run=$(realpath -m "${2:-build/walk-curriculum}")
sources=$(realpath -m "${3:-$data/sources}")
if [[ ! -x "$data/venv/bin/python" || ! -f "$data/confirmation/results.json" ]]; then
  bash benches/iygtw/kimodo/reproduce-straight.sh "$data" "$sources"
fi
manifest="$PWD/benches/iygtw/kimodo"
(cd "$data" && sha256sum --check "$manifest/straight.sha256")
export PYTHONDONTWRITEBYTECODE=1 OPENBLAS_NUM_THREADS=1
if [[ -d /run/opengl-driver/lib ]]; then
  export LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
python="$data/venv/bin/python"
export UV_CACHE_DIR="${UV_CACHE_DIR:-$data/uv-cache}"
"$python" -c 'import sys; assert sys.version_info[:3] == (3, 12, 15)'
uv pip sync --require-hashes --python "$python" benches/iygtw/kimodo/requirements.txt
"$python" benches/iygtw/kimodo/prepare.py "$sources"
nix-shell --run './snail-scheme build --target node benches/iygtw/straight-track.scm && ./snail-scheme build --target node benches/iygtw/residual-adam.scm && ./snail-scheme build --target node benches/iygtw/train-joystick.scm'
node_path=$(nix-shell --run 'command -v node')
export PATH="$(dirname "$node_path"):$PATH"
"$python" tests/iygtw-straight.py
"$python" benches/iygtw/walk-curriculum.py "$data" "$run/fit"
"$python" benches/iygtw/kimodo/confirm-curriculum.py "$sources" "$data" "$run/fit" "$run/prospective"
"$python" benches/iygtw/neural-joystick.py "$data" "$run/joystick"
"$python" benches/iygtw/dagger-joystick.py "$run/joystick" "$run/prospective" "$run/dagger"
(cd "$run" && sha256sum --check "$manifest/curriculum.sha256")
cmp "$run/dagger/joystick-mlp.bin" src/apps/iygtw/walking/joystick-mlp.bin
