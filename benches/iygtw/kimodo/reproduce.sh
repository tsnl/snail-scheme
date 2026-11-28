#!/usr/bin/env bash
# From the repository root: bash benches/iygtw/kimodo/reproduce.sh [directory] [source count]
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
run=$(realpath -m "${1:-build/overnight}")
count=${2:-32768}
case "$count" in 64|1024|8192|32768) ;; *) echo "Choose 64, 1024, 8192 or 32768 sources." >&2; exit 2 ;; esac
mkdir -p "$run"
export UV_CACHE_DIR="${UV_CACHE_DIR:-$run/uv-cache}"
export PYTHONDONTWRITEBYTECODE=1
if [[ -d /run/opengl-driver/lib ]]; then
  export LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
if [[ -z ${SSL_CERT_FILE:-} && -f /etc/ssl/certs/ca-bundle.crt ]]; then
  export SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt
fi
if [[ ! -x "$run/venv/bin/python" ]]; then
  uv venv --python 3.12.15 "$run/venv"
fi
python="$run/venv/bin/python"
"$python" -c 'import sys; assert sys.version_info[:3] == (3, 12, 15), "This recipe uses CPython 3.12.15"'
uv pip sync --require-hashes --python "$python" benches/iygtw/kimodo/requirements.txt
"$python" benches/iygtw/kimodo/prepare.py "$run/sources"
"$python" benches/iygtw/pack-corpus.py cmu "$run/cmu" "$run/cmu.bin" --fetch
cmp "$run/cmu.bin" src/apps/iygtw/walking/corpus.bin
"$python" benches/iygtw/pack-corpus.py cmu "$run/cmu" "$run/transfer.bin" --fetch --transfer
nix-shell --run './snail-scheme build --target node benches/iygtw/train-joystick.scm'
# Use the pinned Node while retaining the local CUDA driver in the loader path.
node_path=$(nix-shell --run 'command -v node')
export PATH="$(dirname "$node_path"):$PATH"
"$python" benches/iygtw/overnight.py "$run" --count "$count"
"$python" benches/iygtw/overnight.py "$run" --transfer "$run/transfer.bin"
"$python" benches/iygtw/calibrate.py "$run" --count "$count"
"$python" benches/iygtw/report.py "$run" --count "$count"
