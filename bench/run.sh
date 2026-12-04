#!/usr/bin/env bash
# Build each benchmark as Snail and as Rust, both for wasm32, and time them in
# one Node. Run from the repository's root, inside `nix-shell`.
set -euo pipefail

rust=bench/rust/target/wasm32-unknown-unknown/release/bench.wasm
(cd bench/rust && cargo build --quiet --release --target wasm32-unknown-unknown)

snail() {
    local entry
    entry=$(uv run snail build "bench/$1.snail" Main)
    echo "$(dirname "$entry")/Main.wasm"
}

cases=$(mktemp)
cat > "$cases" <<JSON
[
  {"name": "fib          snail", "wasm": "$(snail fib)", "call": "main", "args": []},
  {"name": "fib          rust", "wasm": "$rust", "call": "fib", "args": [35]},
  {"name": "collatz      snail", "wasm": "$(snail collatz)", "call": "main", "args": []},
  {"name": "collatz      rust", "wasm": "$rust", "call": "collatz", "args": ["300000"]},
  {"name": "particle     snail", "wasm": "$(snail particle)", "call": "main", "args": []},
  {"name": "particle     rust", "wasm": "$rust", "call": "particle", "args": [20000000]},
  {"name": "particle     snail scalars", "wasm": "$(snail particle_scalars)", "call": "main", "args": []},
  {"name": "spans        snail", "wasm": "$(snail spans)", "call": "main", "args": []},
  {"name": "list         snail", "wasm": "$(snail list)", "call": "main", "args": []},
  {"name": "list         snail own", "wasm": "$(snail list_own)", "call": "main", "args": []},
  {"name": "list         rust box", "wasm": "$rust", "call": "list_box", "args": [10000, 1000]},
  {"name": "list         rust vec", "wasm": "$rust", "call": "list_vec", "args": [10000, 1000]},
  {"name": "tree         snail", "wasm": "$(snail tree)", "call": "main", "args": []},
  {"name": "tree         snail own", "wasm": "$(snail tree_own)", "call": "main", "args": []},
  {"name": "tree         snail own ref", "wasm": "$(snail tree_own_ref)", "call": "main", "args": []},
  {"name": "tree         rust rebuilt", "wasm": "$rust", "call": "tree_rebuilt", "args": [200000]},
  {"name": "tree         rust &mut", "wasm": "$rust", "call": "tree_mut", "args": [200000]},
  {"name": "walk         snail", "wasm": "$(snail walk)", "call": "main", "args": []},
  {"name": "walk         snail ref", "wasm": "$(snail walk_ref)", "call": "main", "args": []},
  {"name": "walk         snail own", "wasm": "$(snail walk_own)", "call": "main", "args": []},
  {"name": "walk         snail own ref", "wasm": "$(snail walk_own_ref)", "call": "main", "args": []},
  {"name": "walk         snail own given back", "wasm": "$(snail walk_thread)", "call": "main", "args": []},
  {"name": "walk         rust &", "wasm": "$rust", "call": "tree_walk", "args": [200000, 20]},
  {"name": "histogram    snail", "wasm": "$(snail histogram)", "call": "main", "args": []},
  {"name": "histogram    snail set", "wasm": "$(snail histogram_set)", "call": "main", "args": []},
  {"name": "histogram    rust", "wasm": "$rust", "call": "histogram", "args": [200000]}
]
JSON
node bench/run.mjs "$cases" "${1:-5}"
