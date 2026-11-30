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

## Routes on the Last Mile road network

The route benchmark asks A* for a trip from the first cab stand to each of
sixteen dispatch destinations and back. Each sample covers all 32 queries.
Loading the map and finding the nearest junctions happen before the timer.
The checksum folds every junction of every path in order. All 48 runs,
including warmups, returned `202132003`.

| Search storage | Median for 32 routes | Range of nine samples |
| --- | ---: | ---: |
| Original mutable arrays | 55.586 ms | 49.340–64.280 ms |
| Persistent integer Patricia table | 226.374 ms | 202.868–242.062 ms |
| Dense value arrays, reuse disabled in A* | 53,021.307 ms | 50,844.559–67,231.753 ms |
| Same dense value arrays, reuse enabled | 48.919 ms | 45.009–50.870 ms |

All four searches use the existing pairing heap. The trie copies one path
per update and needs storage only for discovered junctions. The dense
value search uses two arrays indexed by junction. Negative cost records
a settled junction. A search returns its final predecessor array and
never exposes an intermediate version. Without reuse every value update
copies a map-sized array. With reuse the compiler emits indexed writes.
The original and new dense algorithms differ in their bookkeeping, so
the last two rows isolate the compiler's contribution.

## Packing a GPU upload

Packing 16,384 vertices produces 524,288 bytes. Each vertex has a three-component
position, a two-component texture coordinate and a 32-bit material index.
Creating the vertices and checking the CRC are outside the timer. All 24 runs
produced CRC-32 `2359210365`.

| Packer | Median | Range of nine samples |
| --- | ---: | ---: |
| Mutable destination | 2.210 ms | 1.930–10.444 ms |
| Immutable words and private array reuse | 1.996 ms | 1.933–5.799 ms |

The medians fall within each other's sample ranges. The second implementation
forms each vertex independently and copies its bytes into a private dense array.
These measurements cover CPU packing. They exclude device transfer and rendering.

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

For routes, use `ea829dec1` for the mutable baseline, `70760c934` for
the trie and `9a3bfd00e` for dense value arrays. Run the variants in
that order, then run the dense source with its search reuse disabled.

```sh
./snail-scheme build --release --target node benches/immutability/route.scm
taskset -c 2 node build/benches/immutability/route/main.mjs
```

For the allocating control at `9a3bfd00e`, replace the call to
`reuse-loop` in `emit-let` in `src/snail/shell/compiler/wasm.sld` with
the expression below and rebuild. This disables the pass only inside
`predecessors` and preserves the same resource loader, array builders,
release optimizer and timed application source.

```scheme
(if (match (● fn entry)
      ((Some entry) (= (● entry code) "$snail.shell.game:predecessors"))
      (_ #f))
    value
    (reuse-loop (program-of (● fn module)) name value body))
```


For GPU packing, build `benches/immutability/vertices.scm` with `--release
--target node` and run its `main.mjs` on CPU 2. The samples used the packer from
`1eca755bd` as the baseline and the packer from `e772d8362` for immutable
words. The baseline benchmark imported a private copy of the old packing
library and declared `(legacy-mutation)`. Both ran with the same compiler.
