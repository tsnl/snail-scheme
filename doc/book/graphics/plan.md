# WebGPU design

Games and tools describe what a frame draws with Snail Scheme `Renderer-Frame` values, naming the resources the renderer made: meshes, the bones and material frames of their instances, lights and cameras. One forward renderer draws every application, and can record its resources and frames. [Scene graphs, rendering and replay](rasterizer.md).

The renderer implements that interface on top of the `Gpu` capability. This chapter describes the device operations. [GPU library reference](../libraries/gpu.md).

Device requests, decoding, pipeline creation and readbacks need only ordinary
functions and the runtime's waits. Those waits are suspensions,
scheduled in `snail-scheme` ([task operations](../runtimes/tasks.md)), so nothing
here depends on an engine extension.

## WebGPU through a capability

The `Gpu` of `(snail shell gpu)` mirrors WebGPU's own operations and
descriptors, each a field of the `Gpu`:

```scheme
(let* ((encoder ((● gpu create-command-encoder)))
       (frame ((● gpu current-texture)))
       (pass ((● gpu begin-render-pass)
              encoder
              (new Render-Pass-Descriptor
                (colors (list (Some (new Color-Attachment
                                (view (view-of gpu (● frame texture) 1))
                                (resolve (None))
                                (load (Clear (new Color (red 0.0) (green 0.0) (blue 0.0) (alpha 1.0))))
                                (store #t)))))
                (depth (None))))))
  ((● gpu set-pipeline) pass pipeline)
  ((● gpu set-bind-group) pass 0 group)
  ((● gpu draw) pass 3 1 0 0)
  ((● gpu end-pass) pass)
  ((● gpu submit) (list ((● gpu finish) encoder))))
```

Its operations make buffers, textures, views, samplers, shader modules,
render and compute pipelines, bind groups and query sets, write buffers and
textures, encode copies, render passes and compute passes, and submit
them. A pass begun timed (`begin-timed-render-pass`,
`begin-timed-compute-pass`) writes the device's time into two queries, as
it begins and as it ends; `submit-timed` resolves the queries after the
encoder's commands, submits it and reads the times, and `elapsed-seconds`
answers the time between two. `request-device`, `read-buffer` and
`decode-image` wait for the host by ticket, as does `work-done`, which
waits until the device has done what was submitted, so a loop whose
frames cost the device more than a display frame does not queue them
without bound. The calls are procedural;
the capability keeps them reasonable. A `Gpu` parameter says exactly which
functions touch the device, and a `Gpu` is a record of the operations, so
another one changes what the calls do without changing their callers.
`host-gpu`, in `(snail shell gpu)` itself, runs them on the host's device,
through `host/browser/gpu.mjs` on a page and `host/native/gpu.mjs` on Node:
the browser target provides it to a page's main, and a program on Node
makes it itself, where it uses wgpu ([WebGPU on Node](#webgpu-on-node)).
`with-recorded-gpu` (`(snail shell gpu record)`) records them instead, so a
library is tested without a device (`tests/programs/gpu-record.scm`).
`tests/browser/gpu.mjs` draws, reads back, decodes and dispatches a compute
shader on Chromium's software WebGPU, and `tests/gpu.mjs` runs the checks
that need no screen on Node's device.

It is WebGPU itself, without bookkeeping:

- **Objects are kept by the program.** Each `create-...` call makes an
  object and answers a handle, the id the host gave it. A program makes its
  pipelines, bind groups, buffers and textures once, keeps them in its
  state across frames, and makes them again only when what they depend on
  changes, as a WebGPU program in JavaScript keeps its objects. `destroy`
  lets an object go at the next `submit`, after the commands that use it:
  a buffer's or texture's memory is freed, as WebGPU's `destroy` does, and
  the host forgets any other kind, as JavaScript's collector would. So a
  library destroys what it replaces as soon as it replaces it.
- **A frame's objects go once used.** An encoder goes at `finish`, a pass
  at `end-pass`, a command buffer at `submit`, and the canvas's texture and
  its views at the next `current-texture`.
- **Misuse is WebGPU's to report.** The host's `Gpu` checks nothing a device
  checks: a destroyed object reaches WebGPU's validation, which reports it
  on the page's console.
- **Descriptors are fields.** A descriptor is a list of words and texts in
  a fixed order per kind: an object it names is its id, an enum value
  WebGPU's name for it, a list its count and then its items. An object
  being made crosses to the host as those fields' staged bytes, which
  `host/browser/gpu.mjs` reads with a `DataView` into the dictionary WebGPU
  takes. A render pass and every other command crosses as calls with
  scalar arguments, an attachment's view and then its load and store, and
  a timed pass's query set and indices before the pass begins.
  Buffer and texture contents cross as `Bytes`, which the host hands to
  WebGPU as a view of the program's memory, without a copy. A pipeline's
  layout is WebGPU's `"auto"`, so a bind group is made against a pipeline,
  render or compute (`Gpu-Pipeline`), and a group index.

An earlier version kept books on the program's behalf: objects found by a
resource path each frame, ended at `submit`, evicted under a memory budget
and checked by generation. Finding every object again each frame cost
Siegework more than the old JavaScript renderer spent drawing, so the books
are gone and the program keeps what it makes.

## Pod and WGSL

A record of `F32`, `I32`, WGSL's vectors (`Vec2f`, `Vec3f`, `Vec4f`,
`Vec2i`, `Vec4i`), `Mat4x4f` and other such records derives `Pod`. Its
`Shape`, found by type with `(shape)`, holds its WGSL layout: offsets by
WGSL's rules, so a `vec3f` aligns to 16 and an `f32` may follow it in the
same 16 bytes; the struct declarations it needs; and, for a vertex buffer,
`vertex-layout`'s attributes. `pack` writes a list of values at the
shape's stride, and `pod-bytes` one value. `derive-pod` is a macro beside
the class, as the other derivations are; a deriving macro receives each
field's type, so a shape needs no value. A derived struct is named as its
record is without the hyphens, so shaders refer to the record
`Paint-Uniform` as `PaintUniform`; a hyphen in a field's name becomes an
underscore in WGSL, `exposure-bias` as `exposure_bias`.

A shader is a file of forms, one per WGSL construct, which
`shader-library` prints when its recipe runs; its header in
`src/snail/shell/graphics/wgsl.sld` tabulates the forms. A form the
printer does not know fails the build at its line. The device test
(`tests/gpu/`) draws with a shader from `src/gpu-test/paint.wgsl.scm` and a
uniform from a `Pod` record, so the browser's WGSL compiler checks what the
printer writes; `tests/programs/graphics-wgsl.scm` and `graphics-pod.scm`
check the printing and the layouts.

## Atlases

An `Atlas` is a value the application keeps, made with `make-atlas` once
the device answers: its pages, one `rgba8unorm` texture array; the
pipeline that composes into them; each source image decoded, by its key;
the packer's cursor; and a table of slots, each a picture's page, corner
and version.
`atlas-pictures` places each picture whose version the atlas lacks on the
next shelf, a texel of transparency around it, and composes it in a render
pass of the caller's encoder: each layer is a piece that copies a source
region texel for texel, its colors swapped by a run of a storage-buffer
table, over the layers before it (`atlas.wgsl.scm`). A picture that no
longer fits clears every page, and the pictures asked for are placed
again. The host decodes each source image once, and the atlas keeps it.
A composing's buffers go at its submit. `atlas-url` copies a
region back and encodes it as a PNG data URL (`(snail shell png)`), so an
`img` in the HUD can show a composed portrait.

A page is an image a material may show, and a slot a region of it that a
material frame names, so a sprite's cells are frames of one material. An
atlas composes one picture a call, so a frame that dresses an LPC
character decodes its sheets, each 4.4 MB once decoded.

Slots have transparent gutters, not repeated edge texels: pixel art
samples nearest, which never reads past a slot's edge, so gutters of
repeated texels wait for filtered textures, with mips.

## Instances and the sun

`(snail shell graphics mesh)` holds seven unit shapes, each standing on y =
0 within the unit cell, and makes each a glTF the forward renderer
uploads. `(apps siegework draw)` draws Siegework's batches of
items as instances of those meshes, one solid and one translucent mesh a
shape, sharing one palette of two matte materials: an item's bone places,
scales and turns it, and its material frame gives its color, its glow and
its batch's opacity. An item moving between ticks is placed between where
it was and where it is on the CPU. The sun is a directional light, and the
ambient light and background are one environment.

The lit pass draws into a light target of `light-format`, `rgba16float`,
so a highlight may be brighter than 1. `draw-post`, through a `Post` made
for the canvas's format and size, brings it to the screen in two
full-screen passes (`post.wgsl.scm`). The `Post`'s `Tone` chooses the
curve. `Neutral`, for light already in display terms, takes the shoulder
of Khronos's PBR Neutral curve without its toe: a color whose largest
channel is under 0.8 passes unchanged, so a scene keeps the colors it was
drawn in, and a brighter one is scaled toward 1, keeping its hue, and
desaturated a little. `Filmic`, for physical light, is John Hable's curve
from Uncharted 2 with a white point of 11.2, then encoded as sRGB, since
the canvas's 8-bit formats are not sRGB formats. FXAA, in the reduced form of Lottes's algorithm many
WebGL renderers use, then blends each pixel along the edge its diagonal
neighbors' brightness shows.

Siegework keeps each batch's items until the batch's version changes.

## Scans, sorts and gaussian splats

`(snail shell graphics scan)` computes an exclusive prefix sum of a storage
buffer's `u32` numbers in place, by Blelloch's work-efficient scan
(`scan.wgsl.scm`). A workgroup of 256 invocations scans a tile of 512
numbers in workgroup memory, an upsweep building a tree of partial sums and
a downsweep handing each node the sum to its left, and writes the tile's
total to a buffer of sums one level up. That level is scanned the same way
until one fits in a tile, and each level's scanned sums are then added back
to the tiles below it, top down. A `Scan` is made once for a buffer and a
count, keeping each level's sums, uniform and bind groups, and
`dispatch-scan` encodes it into a compute pass; dispatches in a pass see
the writes of those before them.

`(snail shell graphics radix-sort)` sorts `u32` keys and their `u32` values,
least-significant digit first, eight bits a pass (`radix-sort.wgsl.scm`).
A pass's workgroups share the blocks of 256 keys in runs, the first
workgroup taking the first run. A pass counts each run's keys by digit into
a table laid out digit-major, 256 words a workgroup, and scans the table
with a `Scan`, which gives where each run's keys of each digit start. It
then scatters each key and its value there, a block at a time, after the
keys of its digit earlier in the run. A key's rank in its block is a count
of the matching digits before it in workgroup memory, the simplest stable
ranking, so every pass is stable and the passes together sort. A table
laid out by block, as the sort's was at four bits a pass, would hold as many
words as there are keys at 256 digits; by workgroup it holds a million at
most. A `Sorter` sorts 8, 16, 24 or 32 bits from one pair of keys and
values into another. Its passes alternate between the second pair and a
spare pair of its own so that the last pass writes the second pair, so it
sorts a pair in place only when the passes are even: 16 or 32 bits. Both
libraries are building blocks with no knowledge of what they order.

`(snail shell graphics splat)` renders 3D Gaussian Splatting (Kerbl et
al., 2023) with them. A `Gaussian` is a `Pod` record: its center, the row
of the transforms table that places it, a unit quaternion, its standard
deviations and its opacity, already activated. Its quaternion and its
deviations with its opacity are f16s (`Vec4h`), so a record is 32 bytes
where floats took 48; its center stays a float, since f16s step by 0.004
six units from the origin, more than a tenth of the size of three in four
of bicycle's trained gaussians. Its 16 spherical-harmonic
colors, to degree 3, sit beside it in a buffer of f16s two to a 32-bit
word, 26 words a gaussian: 104 bytes where 48 floats took 192. Each degree
starts a word of its own, so a kernel reading one degree reads only its
words, and kernels unpack them with WGSL's own `unpack2x16float`, which
every device has, where `shader-f16` is missing from Chromium's WebGPU on
NVIDIA's Vulkan driver and from SwiftShader. A
program makes its `Splats` once with room for its gaussians and its
transforms, writes `Cloud`s of packed gaussians where it likes, and writes
the transforms table whenever things move, so clouds are posed and
composed without touching their gaussians. A frame is a compute pass and a
draw, each in a pass the caller begins:

- `sort-splats` projects every gaussian, an invocation each
  (`splat-project.wgsl.scm`): its transform carries its center and its
  covariance R S Sᵀ Rᵀ into the world, the view and the pinhole's Jacobian
  at its center carry the covariance to the screen (EWA splatting), 0.3
  pixels² of blur keeps it at least a pixel wide, and its inverse is the
  conic the fragment stage evaluates. Its color is its harmonics seen from
  the eye in its own frame, through the inverse of its transform. Its key
  is its depth's bits inverted, so a radix sort of the keys puts far before
  near; a culled gaussian keeps radius 0 and the largest key.
- `draw-splats` draws a square of each gaussian's radius per instance, in
  sorted order (`splat-draw.wgsl.scm`), whose fragments blend
  `exp(-dᵀ conic d / 2)` times its opacity over what is drawn.

This is the reference's math with a global sort and blended quads in place
of its tiled rasterizer, so it needs no per-tile lists. `(snail shell
graphics ply)` reads the binary PLY files 3DGS trains into a `Cloud`, its
header parsed into where each property sits, every gaussian activated and
given the same transform row. Its `write-ply` writes such a file from a
cloud as training keeps it, a `Trained`: the properties in the reference's
order, nothing activated, the rows that are no gaussian left out. `write-cloud` sends a cloud to the device
65,536 gaussians at a time, since a write's bytes are copied whole into the
runtime's memory on their way and a trained scene's run to a gigabyte.

`(snail shell graphics splat-view)` draws the same splats tile by tile, as
training renders them ([differentiable
splatting](tensors.md#differentiable-splatting)): `splat-train`'s graph,
rendered for viewing, lowered to a program that is given the splats' own
gaussians, coefficients and transforms with `bound`. Its params view each
`Gaussian` record as a row of floats, narrowed at the offsets its `Pod`
layout gives. Each activated scale and opacity goes back to the logarithm
and logit the renderer activates. Each transform row becomes a
`Placement`, gathered per gaussian. The program's steps go into the
caller's compute pass, and a triangle in the caller's render pass presents
the image. It blends front to back in floats, over black, and stops where a
pixel's transmittance would fall under 1e-4. The quads blend back to front
in the target's eight bits and never stop early. Both clamp alpha to 0.99,
skip what is under 1/255, and cull a gaussian under 1/255 opacity. Where
two gaussians stand at one depth, the quads draw the later one over the
earlier, and the tiles put the earlier in front.

`src/apps/splats/compare.scm` measures the two on Node, at the views a
scene was photographed from, each frame's passes timed on the device. On
bicycle as `src/apps/train` trains it (4,194,304 gaussians), at
1237x822, on an RTX 5090, over eight photographs' views:

| | Compute pass | Render pass | PSNR against the photograph |
| --- | --- | --- | --- |
| Quads | 1.37 ms | 2.98 ms | 25.23 dB |
| Tile by tile | 16.10 ms | 0.01 ms | 25.55 dB |

The tiles' image is closer to the photographs at every view, since
training fitted the cloud to this renderer. The PSNR between the two
renderers' images is 38.3 dB on average, and 31.4 at the least. The
tiles take 3.7 times as long. Their blend alone took 1.72 ms, less than
the quads' draw. Their two sorts took 1.92 and 0.85 ms. When this was
measured, before tensor graphs were fused
([#875](https://github.com/tsnl/snail-scheme/issues/875)), most of the rest
of their 273 steps were the projection's tensor kernels, a buffer each.

`src/apps/splats` opens on one procedural ring written three times on three
transform rows, which it turns each frame, and shows a trained scene in
their place: a `.ply` dropped on the page, picked, or named by
`?cloud=ADDRESS`. A reconstruction's frame has no up of its own, so the
viewer takes it from the cameras that photographed the scene, COLMAP's
`images.bin`, read by `(snail shell graphics colmap)`, whose `poses-up` is
the mean of their ups. It turns the cloud upright by its transform row,
where the harmonics turn with it, and starts at the first camera. `(snail
shell graphics fly)` flies the view, as it does the path tracer's, and its
`upright` is the turn. Mip-NeRF 360's bicycle as
`src/apps/train` trains it, a 1 GB file of 4,194,304 gaussians, took 22
seconds to read in Chrome and flew at the display's 60 frames a second on
an RTX 5090. T toggles drawing tile by tile. Every two seconds the console
has the frame rate and one frame's compute and render passes, timed on the
device where it has timestamps.

`tests/programs/graphics-splat.scm` reads and writes PLY clouds. On a
device, the integration tests check all 300,000 outputs of a three-level
scan and the stable order of 5,000 sorted keys. They also draw three
gaussians spanning two workgroups before and after changing a transform.
The quad and tile renderers produce matching colors within the readback
tolerance. On an RTX 5090, through headless Chromium on Vulkan, the
viewer keeps 60 frames a second with room for 60,000, 1,000,000 and
4,000,000 gaussians, the gaussians it does not write culled but sorted and
drawn; from submit to the queue's completion takes 3.9, 3.8 and 5.8 ms at
the median.

## Middleware, not a renderer

The graphics libraries are middleware: composable WebGPU pipelines and packers
whose interfaces are buffers and textures, in WebGPU's own terms. The
application decides what to pack, when to copy, and how to stitch passes
together. A higher-level operation such as drawing a sphere is a helper that
prepares the buffers a pipeline expects, not a call into a renderer.

**The ABI is not stable, on purpose.** A pipeline's interface is a `snail-scheme`
record deriving `Pod`, and it changes when the pipeline does. Nothing is hidden
behind a renderer object: every pass, buffer and layout is a value the
application can read, replace or extend.

- **No bindless.** Core WebGPU has no binding arrays, so each material is
  a bind group, and pictures that share a material live in atlas pages
  its frames choose regions of.
- **Indexed draws.** Each primitive of a mesh is one direct draw of all
  the mesh's instances, from their first record.
- **Filtered textures** are **proposed**: the atlas would then carry gutters
  of repeated edge texels and mips, UVs would wrap in slot space (`fract`
  to repeat, `clamp` to clamp) with samples half a texel inside the slot,
  and a filtered sample would use `textureSampleGrad` with derivatives of
  the unwrapped UVs, so the wrap cannot spike the mip level. Pixel art
  samples nearest today, which needs none of this.

## WebGPU on Node

On Node the device is [wgpu](https://github.com/gfx-rs/wgpu)'s, the WebGPU
implementation Firefox and Deno use, in the program's process through the
repository's own binding, `crates/snail-scheme-gpu`
([its README](../../../crates/snail-scheme-gpu/README.md)). That is a Node
addon, built with [napi-rs](https://napi.rs), which answers the imports of
`(snail runtime gpu)` as `host/browser/gpu.mjs` answers them on a page:
it reads each descriptor's staged fields itself and keeps the program's
objects by id, so `host/native/gpu.mjs`, between the program and the
device, is a table of calls, the waits and the trace's timeline. The
builder compiles the addon for the machine it builds on, in a Cargo target
of its own (`scripts/build-gpu`, `build/native-gpu`), and a Node build of
a program that may ask for a device ships it in its package as
`host/native/snail-scheme-gpu.node`
([a Node package](../snail-scheme/workspaces.md#a-node-package)), so the
package runs on machines of the builder's system and architecture. It
loads at the program's first `request-device`, so a program that never
asks for a device needs none. On Linux, wgpu reaches the GPU through
Vulkan, opening the loader by name, and the loader finds the system's
driver. NixOS keeps no loader where the dynamic linker looks, so
`shell.nix` names nixpkgs' in `LD_LIBRARY_PATH`; outside the shell, NixOS
needs the same, or `vulkan-loader` among `nix-ld`'s libraries. The shell
also adds Mesa's lavapipe, Vulkan on the CPU, to the system's drivers:
wgpu prefers a GPU, and on a machine without one, as CI is, the checks run
on lavapipe. A program on Node makes the `Gpu` itself, as
`tests/gpu/node.scm` does:

```scheme
(define (main (host Host) (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((gpu (host-gpu host)) (info ((● gpu request-device))))
    (result-let* ((_ (write-line out
                                 (string-append "format: " (texture-format-name (● info format)))))
                  (_ (device-checks gpu out)))
      ((● gpu work-done))
      (Ok (unit)))))
```

Node has no screen: there `current-texture` fails, so a program draws into
textures of its own, which are `rgba8unorm`, and reads them back.

Timestamps resolve to nanoseconds at the device's own resolution, where
Chromium rounds a page's to 100 μs so that a page cannot time what it
should not see: a program on Node is no page, and can time a kernel of a
few microseconds. A traced run times each pass as a page does
([Traces](../snail-scheme/toolchain.md#traces)); the addon resolves and
reads the times.

Node decodes no images of its own either, as a browser does, so
`decode-image` there is npm's
[`@napi-rs/canvas`](https://github.com/Brooooooklyn/canvas) package, a 2D
canvas over Skia, which the repository's `package.json` pins and `npm ci`
installs, and which loads at a program's first decode. It reads what a
browser reads, JPEG, PNG, WebP, GIF and AVIF among them, and gives the same
texels: turned as the image's EXIF orientation says, with straight alpha.
An image is decoded off the program's thread, then drawn on a canvas and
read back on it. A canvas keeps each color multiplied by its alpha, as a
page's bitmap does, so both hosts give a color exactly where the image is
opaque and round it alike where it is not: (200, 100, 50) under an alpha
of 3 comes back (170, 85, 85), and under an alpha of 0, black. A 4946 by
3286 JPEG took 127 to 171 ms, about 50 ms of it on the program's thread,
and four at once 256 to 265 ms; a 1237 by 822 one took 10 to 16 ms. The
package is MIT. The binary it installs holds Skia, which is BSD-3-Clause,
and its bill of materials lists four MPL-2.0 crates among permissive ones.

### What Node offers beyond a page

On an RTX 5090 under Vulkan, Node's device has what Chromium's lacks there:

- **f16 in shaders.** NVIDIA's driver has 16-bit storage and arithmetic
  but not 16-bit stage inputs and outputs (`storageInputOutput16`), and
  Dawn, Chromium's WebGPU, offers no `shader-f16` there; wgpu does.
- **Cooperative matrices.** wgpu's `wgpu-cooperative-matrix`, WGSL's
  `enable wgpu_cooperative_matrix;` with `coop_mat16x16` and its
  `coopLoad`, `coopMultiplyAdd` and `coopStore`, takes f16 inputs to f16
  or f32 sums, as the driver's `VK_KHR_cooperative_matrix` offers them.
  Dawn's own, `chromium-experimental-subgroup-matrix`, needs its unsafe
  APIs and offers only 8-bit integers there, having no f16. The driver
  also has fp8 and bf16 cooperative matrices, which wgpu does not offer
  yet. `tests/gpu/node-matrices.scm` multiplies two 4096 by 4096 f16
  matrices on the tensor cores at 48 to 50 TFLOPS, a subgroup a tile with
  nothing staged, and at 6.6 TFLOPS an element an invocation through f32
  tiles; the products agree exactly. Those are 23% of the card's 209.5
  dense TFLOPS for f16 to f32 sums and 6% of its 104.8 for f32.

A matrix product written for tensor cores is written for one host's
extension: wgpu's and Chromium's differ in spelling and in what they
offer, and neither is in WebGPU yet.

### Calls and waits

The device was Dawn's, through npm's `webgpu` package, until wgpu's
measured faster. Calls cost less, and waits as much, on the 5090:

| Per dispatch | Dawn | wgpu |
| --- | --- | --- |
| Binding and dispatching, on the program's thread | 0.81 μs | 0.32 μs |
| Encoding and running | 2.3 μs | 1.75 μs |
| Submitting a copy and reading it back | 19–23 μs | 24–26 μs |

Training bicycle for 3,000 steps took 25.4 and 25.8 s against Dawn's 32.1
and 37.1, at the same held-out PSNR: 6.6 to 6.9 ms a step against 8.2 to
8.8 while the step is the host's to encode, and 11.7 against 12.7 to 16.4
once gaussians fill the device. The addon is 5.3 MB to Dawn's 21.5. A
page's Chromium only records each call for its GPU process, which encodes
in parallel, so a long batch runs about as fast there, but a round trip
took 500 to 600 μs.

A wait settles only as the device is polled. The device finished a copy
in about 10 μs; a thread of Node's pool that blocked until then answered
in 110 μs on an idle machine and 37 μs with a core kept busy, the cost of
two wake-ups across threads. So `host/native/gpu.mjs` polls at each turn
of Node's loop, which answers in 11.5 μs, and only after a millisecond
blocks a pool thread instead, so that a long wait holds no core.

### Checks

A debug build's device checks what a browser's does: every call, the
bounds of shaders' memory, loops, which wgpu bounds so that none runs
forever, zeroed workgroup memory, and an indirect call's arguments. A
release build's runs its shaders unchecked, which its package's entry
asks for: shaders index memory without bounds checks and loop without a
bound, workgroup memory starts as the device leaves it, and indirect
arguments go to the device unchecked. wgpu checks every call either way;
it has no switch for that. Buffers and textures still start zeroed: WebGPU
promises it, and a tensor program's params start at zeros, Adam's moments
among them. A shader that reads past its memory, or reads workgroup memory
before writing it, reads what is there in a release build; the shaders
here reset their workgroup memory before reading it.

What the checks cost depends on the kernel. Bounds checks cost nothing
measurable. Bounding loops does: unbounded, the f32 product above ran at
10.2 TFLOPS instead of 6.6, and the cooperative one at 45 instead of 49,
as NVIDIA's compiler schedules each loop differently. Training took 24.2
to 25.0 s for 3,000 steps either way.

An indirect dispatch checked by wgpu took about 1 μs more to submit and 3
μs more to finish than a direct one, and unchecked the same; Dawn's took
0.26 ms and 0.22 ms more, giving each a new mappable buffer
(crbug.com/dawn/849), as Chromium's still does for a page. Kernels sized
by a count the device computes avoid them anyway: they run a fixed number
of workgroups, at most 4,096, which read the count and loop over the work
below it (`radix-sort.sld`, `bvh.sld`). That costs the device less than
launching exactly the workgroups the count needs: eight dispatches of a
kernel storing each key took 0.026 ms over 1.65 million keys, and 0.034
ms dispatched indirectly with Dawn's checks skipped; over 33.5 million
keys, 0.637 and 0.821 ms. A few thousand long-lived workgroups beat a
workgroup for each block.

### Naga

Naga, wgpu's WGSL compiler, refuses two things Dawn's Tint accepts, and
the addon rewrites both before compiling (`for_naga`): the
`enable subgroups;` WebGPU requires
([gfx-rs/wgpu#5555](https://github.com/gfx-rs/wgpu/issues/5555)), and
`subgroupElect`, which it lacks, as `subgroupExclusiveAdd(1u) == 0u`.
Firefox's WebGPU is wgpu, so a page there needs the same. Naga's SPIR-V
also met a NaN the forward shader had made where Tint's had not: a light
straight behind what the camera sees has no half vector, and lavapipe's
`max` keeps the NaN its normal is where NVIDIA's drops it, so the shader
uses the surface's normal there.

### WebGL

A page keeps the browser's WebGPU. wgpu can also run over WebGL 2 in a
page, compiled to Wasm, but WebGL 2 is OpenGL ES 3.0: no compute shaders,
and no storage buffers or textures, which wgpu cannot emulate. Every
application needs one of them. The raster games tone-map in a compute
pass that writes a storage texture, and their atlas and forward renderer
read storage buffers; splats, training, tensors and the tracer are
compute throughout. A WebGL fallback would show the raster games at most,
and only once their post-processing and storage reads had a fragment-only
path of their own.

## Device baseline

The device requires `float32-filterable` and `rg11b10ufloat-renderable`.
It enables `indirect-first-instance` when available for callers of the raw GPU API. Other optional features include `texture-compression-bc`,
which phones lack, `shader-f16`, which SwiftShader, the tests' adapter,
lacks, `timestamp-query`, for profiling, and `subgroups`, which splat
training's backward pass sums over; `request-device` answers which it got.
Raised limits, as far as the adapter allows: buffer and storage-binding
sizes of 2 GiB less a word, the most a 32-bit size holds, 16384-texel
textures, 64 bytes of color attachments per
sample, and 32 KiB of workgroup memory. Texture
heaps start uncompressed; a later `reset` may choose BC.

## Design choices

- Images are decoded by the host behind `decode-image`, a host operation
  that waits, rather than in `snail-scheme`. It answers nothing for bytes
  the host does not decode.
- `update` only computes: prefetching happens from `draw`.
- Shader sources are S-expression files printed by `generate-library`
  recipes, since a quoted form is a literal only. A shader's structs come
  from `Pod` at run time: `(string-append (declarations shape) shader)`.
