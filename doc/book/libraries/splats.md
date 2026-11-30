# Gaussian splats

Training and viewing use one tiled renderer for 3D Gaussian Splatting
(Kerbl et al., 2023). `(snail shell graphics splat)` manages Gaussian
clouds and their PLY files. `(snail shell graphics splat-train)` provides
the differentiable renderer, a viewing mode, and the COLMAP reader used
to load the training cameras. `src/apps/splats` views clouds and
`src/apps/train` trains them. [Tensors and training](../graphics/tensors.md)

## `(snail shell graphics splat)`

Each `Gaussian` occupies one record in a storage buffer and is placed
by a row in the transforms table. A program allocates those buffers
with `make-splats`, uploads clouds with `write-cloud`, and can pose
them by changing the transforms with `write-transforms`. The renderer
reads these buffers on every frame.

A `Gaussian` keeps its center as floats and its rotation and its scale
with its opacity as f16s (`Vec4h`), 32 bytes a record; `cloud-gaussian`
reads one back. Each gaussian's 16 colors of coefficients are f16s two to
a 32-bit word
(`harmonic-words`, 26 a gaussian), each degree from a word of its own,
so that color k's three start at the word's half 3k plus its degree
(`harmonic-half`). `write-harmonics!` rounds a gaussian's floats into
them, and `cloud-coefficient` reads one back.

Gaussians a program has not written are zero, so transparent and culled.
`write-cloud` sends a cloud 65,536 gaussians at a time, since a write's
bytes are copied whole into the runtime's memory on their way and a trained
scene's run to a gigabyte.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/splat.sld)

### PLY files

The PLY files 3D Gaussian Splatting trains: `read-ply` reads one into a
`Cloud` for `splat`, its header parsed into where each property sits and
each gaussian activated (scales through `exp`, opacity through the
sigmoid, the quaternion normalized), every gaussian on one row of the
transforms table, so a file is one posable cloud. `write-ply` writes a
`Trained` cloud as the reference implementation would, properties in its
order and nothing activated, so what reads the reference's files reads
these.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/splat.sld)

## `(snail shell graphics splat-train)`

Gaussian splatting as a differentiable tensor graph. `render` draws a
`Cloud` of params (`splat-params`) from a camera param (`camera-param`, 16
floats in COLMAP's convention) into an image of a `Sensor`'s size, for
`Training` or `Viewing`, and `grad` differentiates its loss back to every
param (`cloud-views`); `photometric-loss` is L1 with D-SSIM.

Projection is ordinary tensor operations, so its gradient is derived.
Binning into 16x16-pixel tiles is custom kernels around a filter of the
gaussians that reach a tile, a sort of those by depth and a stable sort by
tile, and passes no gradient; rasterizing and SSIM are
custom nodes with hand-written adjoints. The sensor's capacity bounds the
tile entries, and the entries asked for are counted on the device, so the
tile sort and the ranges cover only those
([differentiable splatting](../graphics/tensors.md#differentiable-splatting)).

Tiles are `tile-side`, 16, pixels a side, as gsplat's are. Smaller tiles
spend less blending on pixels a gaussian misses, but bin each gaussian
into more tiles. On bicycle on an RTX 5090, 8-pixel tiles made training's
step 7,000 faster on the device, 19.6 ms against 20.6, but the run reached
that step in 130 s against 112, since early gaussians are large and
binning walks every tile each one reaches, a thread a gaussian. They
slowed the viewer's frame from 5.6 ms to 6.2. 4-pixel tiles, measured
before binning kept to the gaussians that reach a tile, slowed it from
6.0 ms to 9.8.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/splat-train.sld)

### COLMAP reconstructions

COLMAP's sparse reconstructions, `cameras.bin`, `images.bin` and
`points3D.bin`: each camera's intrinsics (`read-cameras`), each image's pose
and file name (`read-images`), and each point's position and color
(`read-points`). A pose maps the world into the camera, with +z forward and
+y down the image. Only the undistorted models training draws through are
read, `SIMPLE_PINHOLE` and `PINHOLE`; a distorted one is refused.
`camera-sized` scales a camera to the size of the photographs actually
loaded, each axis by its own ratio, and `poses-up` is the mean of the
cameras' ups, the up a reconstruction lacks.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/splat-train.sld)

### Viewing as training draws

`make-splat-view` lowers the renderer's viewing mode to a program that
reads the cloud's GPU buffers. Write the camera with `write-view-camera`,
project, bin, and blend in a compute pass with `encode-splat-view`, then
present the image with `present-splat-view` in a render pass.

The renderer blends front to back in floats over black. It stops when
a pixel's transmittance would fall below 1e-4. The view specifies the
number of tile entries it can hold.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/splat-train.sld)

### Fitting

Fitting a cloud to photographs, as three tensor graphs a host lowers once
for a capacity of gaussians and runs on one set of params:
`training-step`, the loss against a target photograph, Adam's step on every
param and the statistics densification decides by; `densification`, which
clones small gaussians and splits large ones whose screen-space gradient is
large, prunes the transparent and the huge, and lays the cloud out again,
kept rows first; and `opacity-reset`. Every row of every param is a
gaussian, and `live` says which are drawn, so a cloud grows within its
capacity. The schedule is the host's
([training on photographs](../graphics/tensors.md#training-on-photographs)).

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/splat-train.sld)
