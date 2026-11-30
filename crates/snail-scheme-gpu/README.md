# snail-scheme-gpu

The `Gpu` capability's host on Node: a Node addon over
[wgpu](https://github.com/gfx-rs/wgpu), built with
[napi-rs](https://napi.rs), which answers the imports of
`(snail runtime gpu)` as `host/browser/gpu.mjs` answers them on a page,
reading each descriptor's staged fields itself
([WebGPU on Node](../../doc/book/graphics/plan.md#webgpu-on-node)).
`host/native/gpu.mjs` loads it at a program's first `request-device`.

The builder compiles it with `scripts/build-gpu` whenever a Node program
may ask for a device, into its own Cargo target, `build/native-gpu`, and
copies it into the program's package as
`host/native/snail-scheme-gpu.node`. To build it alone:

```sh
scripts/build-gpu build/native-gpu build/snail-scheme-gpu.node
```

Beyond the features `host/browser/gpu.mjs` asks for, the device
has two of wgpu's own when the adapter does, which a program sees in
`device-features`: `wgpu-cooperative-matrix`, WGSL's
`enable wgpu_cooperative_matrix;` with `coop_mat16x16` and its
`coopLoad`, `coopMultiplyAdd` and `coopStore`, and `wgpu-int16`.
It also names each cooperative matrix configuration the device has, as
`wgpu-cooperative-matrix-16x16x16-f16-f32`, which a `matmul` of halves looks for.
`tests/gpu/node-matrices.scm` multiplies f16 matrices with them.
`SNAIL_GPU_WITHOUT` names optional features, separated by spaces, that
the device is opened without, as `tests/gpu.mjs` opens it once without
cooperative matrices.
