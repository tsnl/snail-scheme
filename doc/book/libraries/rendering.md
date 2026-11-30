# Rasterized graphics

Games and tools draw with `(snail shell graphics renderer)`: a renderer makes resources, each under a name, disposes of them when told, and draws one `Renderer-Frame` at a time, which names them. Every draw is of instances of a mesh, each placed by its bones and shown by a material frame. A renderer made with an output port records each resource, disposal and frame, which `replay!` makes and draws again. The libraries below make what it draws and finish its frames. [Forward rendering and recording](../graphics/rasterizer.md).

## `(snail shell graphics atlas)`

Pictures composed on the GPU into padded slots of texture-array pages. A
`Picture` is `Layer`s of regions of encoded images, each with its colors
swapped as listed, so art drawn in one palette is recolored, as LPC's skin
ramps are. `make-atlas` makes the `Atlas`, a value the application keeps
with the rest of its state; `atlas-pictures` composes the pictures it lacks
in a render pass of the caller's encoder, and `atlas-slot` says where each
is: a page is an image a material may show, and a slot a region its frames
name. `atlas-url` reads a region back as a PNG data URL, so a HUD's `img`
shows a composed portrait.

The host decodes each source image once, and the atlas keeps it. Slots are
placed on shelves; when a picture no longer fits, every page is cleared and
the pictures asked for are placed again. A slot keeps a transparent texel
around its picture, so nearest sampling at its edge never reads a
neighbour; gutters of repeated texels would be needed only for filtered
textures, with mips, which the atlas does not have.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/atlas.sld)

## Unit shapes

A section of `(snail shell graphics gltf)` ([glTF scenes](tracing.md)).

The unit shapes low-poly scenes are built from (`Box`, `Pyramid`, `Prism`,
`Sphere`, `Tile`, `Tetrahedron` and `Octahedron`), each standing on y = 0
in the unit cell, with faces of their own vertices so they shade flat.
`shape-gltf` makes a glTF of one shape drawn with a given material, which
`create-gltf-mesh!` uploads; `shape-data` places a shape's vertices and indices
in a larger glTF's buffer, as `(snail shell graphics forward)` does.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/gltf.sld)

## `(snail shell graphics renderer)`

The forward renderer, and what it draws with: palettes of materials and
images, meshes, light sets, directional lights and the cascades of those
that cast shadows, and skies, each made whole and never changed. A
`Renderer` makes them on its device, each but a palette under a name a
frame uses. `dispose!` lets a resource's GPU objects go and leaves a
tombstone any later use of its handle fails on; its name may then be
given to another. `release-renderer!` disposes of what is left. A
renderer made with an output port records what it makes and disposes of
and each frame, and `replay!` does them again on another device.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/renderer.sld)

### Recordings

A renderer's recording: entries, each a kind and its bytes, a change to
its resources or a frame, written as a JSON header line and base64 lines of at
most 24 KiB each. `read-entries!` stops right after the last entry it
was asked for.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/renderer.sld)

## `(snail shell graphics forward)`

The forward renderer's passes, as sections of one module: the cameras and
planes every rasterizing pass shares, a scene's buffers and textures on the
device, its lights and environment, the frame's shadow, opaque, translucent
and full-screen passes, and reading a frame back. A program draws through
`(snail shell graphics renderer)`, which calls them.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/forward.sld)

### Cameras and planes

What every rasterizing pass shares: a `Camera-3D`, its view-projection and
its inverse in closed form for a `Pinhole` or `Parallel` lens, and `Plane`,
a texture with the view passes draw to and read.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/forward.sld)

### Full-screen passes

Full-screen passes after a frame is lit. A frame draws into a
`light-format` target, `rgba16float`,
so a highlight can be brighter than 1, and `draw-post`, through a `Post`
made for the canvas's format and size, brings it to the screen: tone mapping
by a `Tone`, then FXAA. `Neutral` leaves a color whose largest channel is
under 0.8 as it is, for scenes already in display terms; `Filmic` is John
Hable's curve, for physical light.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/forward.sld)

## `(snail shell graphics fly)`

A camera that flies, +y up. `steered` takes drags, W, A, S, D, Q, E, the
wheel and the exposure keys `[` and `]`; `flown` moves it by the time
elapsed. It starts back from a scene's box with `fly-over`, or where it is
put with `fly-at` and `fly-toward`; `fly-eye`, `fly-target`, `fly-fov` and
`fly-exposure` say where it is and how it sees, and `fly-camera` is the
rasterizer's camera. `upright` stands a scene whose up is another way. The
glTF viewer and the splats viewer share it.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/fly.sld)
