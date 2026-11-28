#!/usr/bin/env bash
# Run from any directory with Nix, uv and an NVIDIA driver available.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
run=$(realpath -m "${1:-build/straight-walks}")
sources=$(realpath -m "${2:-$run/sources}")
mkdir -p "$run"
export UV_CACHE_DIR="${UV_CACHE_DIR:-$run/uv-cache}"
export PYTHONDONTWRITEBYTECODE=1
if [[ -d /run/opengl-driver/lib ]]; then
  export LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
if [[ ! -x "$run/venv/bin/python" ]]; then
  uv venv --python 3.12.15 "$run/venv"
fi
python="$run/venv/bin/python"
"$python" -c 'import sys; assert sys.version_info[:3] == (3, 12, 15)'
uv pip sync --require-hashes --python "$python" benches/iygtw/kimodo/requirements.txt
"$python" benches/iygtw/kimodo/prepare.py "$sources"
nix-shell --run './snail-scheme build --target node benches/iygtw/straight-track.scm'
node_path=$(nix-shell --run 'command -v node')
export PATH="$(dirname "$node_path"):$PATH"
"$python" tests/iygtw-straight.py
"$python" benches/iygtw/kimodo/straight.py "$sources" "$run/data"
"$python" benches/iygtw/straight-study.py "$run/data" "$run/final"
"$python" benches/iygtw/kimodo/straight.py "$sources" "$run/confirmation-data" --confirmation
"$python" benches/iygtw/straight-study.py "$run/confirmation-data" "$run/confirmation" --frozen "$run/final"
manifest="$PWD/benches/iygtw/kimodo/straight.sha256"
(cd "$run" && sha256sum --check "$manifest")
