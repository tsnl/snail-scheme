# Immutable updates on WasmGC

All times are medians of nine samples, in milliseconds. Each column used the
release build for the indicated local Git commit on an Intel Core Ultra 7
270K Plus under Linux with Node v26.8.1, pinned to logical CPU 2. The first
three iterations of each kernel and the first twelve shifts warmed the same
Wasm instance. Compilation, loading and reporting were outside each timer.

| Workload | In-place baseline | Value updates | Value updates with static reuse | Checksum |
| --- | ---: | ---: | ---: | ---: |
| Two million three-field meter updates | 0.746 | 1.371 | 0.991 | 1806966208 |
| 65,536 updates to 1,024 flat counters | 0.027 | 18.307 | 0.028 | 2129984 |
| The same counters in a persistent Patricia trie | — | 5.157 | 5.035 | 2129984 |
| 65,536 trie updates retaining older roots | 9.808 | 9.570 | 9.614 | 917504 |
| 240 Last Mile simulation ticks with six cars | 28.975 | 29.030 | 28.952 | — |

The flat array copies all 1,024 slots on each persistent update. Private-loop
reuse recovers the in-place running time on this workload. With a retained
version, the persistent integer table copies only the affected trie path.
The dense histogram and the snapshot workload serve different needs. The
shift port makes pedestrians immutable and lets render snapshots share their
resident list. Other game state, including the physics solver, still mutates.
The shift benchmark runs the simulation without rendering or taking snapshots.
Small shift differences are within the spread of these runs. Each variant
was timed in a separate process, in baseline, value, then reuse order.

## Reproduction

Use a separate checkout for each revision.

| Variant in the sample file | Commit | Change |
| --- | --- | --- |
| before | `4fb7bbd48` | Mutable meter and counters, original pedestrian update |
| value | `8d255ecf2` | Persistent updates, immutable pedestrian transition |
| reuse | `88a9ca383` | The compiler proves private loop accumulators can reuse storage |

In the pinned Nix shell, build and run the two programs from that checkout.

```sh
./snail-scheme build --release --target node benches/immutability/kernels.scm
taskset -c 2 node build/benches/immutability/kernels/main.mjs
./snail-scheme build --release --target node benches/last-mile/shift.scm
taskset -c 2 node build/benches/last-mile/shift/main.mjs
```

Each kernel prints its name, elapsed nanoseconds and checksum. The shift prints
elapsed nanoseconds. The Last Mile integration test separately checks movement,
snapshot isolation and fare settlement. All recorded observations are in
[samples.csv](samples.csv).
