# Rasterized graphics

Games and tools draw with `(snail shell graphics renderer)`: it keeps meshes, lights, environments and ground fields, each named by an ID it gives, and draws one `Scene` a frame, which names them (`(snail shell graphics scene)`). Every draw is of instances of a mesh, each placed by its bones and shown by a material frame. Supplying an output port in `RendererConfig` records commands that another renderer can replay. The libraries below build what it draws and finish its frames. [Forward rendering and API tracing](../graphics/rasterizer.md).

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

## `(snail shell graphics mesh)`

The unit shapes low-poly scenes are built from (`Box`, `Pyramid`, `Prism`,
`Sphere`, `Tile`, `Tetrahedron` and `Octahedron`), each standing on y = 0
in the unit cell, with faces of their own vertices so they shade flat.
`shape-gltf` makes a glTF of one shape drawn with a given material, which
`create-mesh!` uploads; `shape-data` places a shape's vertices and indices
in a larger glTF's buffer, as `(snail shell game scenery)` does.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/mesh.sld)

## `(snail shell graphics batches)`

A low-poly scene of unit shapes in batches, as `(snail shell app)`'s
`draw-frame` draws it: a `Frame` is a camera, a sun and an ambient light, a
background and `Batch`es of `Item`s, each a shape placed, colored and
glowing. Each shape is a solid and a translucent mesh sharing one palette,
and an item is an instance whose material frame is its color, glow and
batch's opacity. A batch's items are made only when its version changes.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/batches.sld)

## `(snail shell graphics raster)`

What every rasterizing pass shares: a `Camera3D`, its view-projection and
its inverse in closed form for a `Pinhole` or `Parallel` lens, and `Plane`,
a texture with the view passes draw to and read.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/raster.sld)

## `(snail shell graphics passes)`

Full-screen passes after a frame is lit. A frame draws into a
`light-format` target, `rgba16float`,
so a highlight can be brighter than 1, and `draw-post`, through a `Post`
made for the canvas's format and size, brings it to the screen: tone mapping
by a `Tone`, then FXAA. `Neutral` leaves a color whose largest channel is
under 0.8 as it is, for scenes already in display terms; `Filmic` is John
Hable's curve, for physical light.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/passes.sld)

## `(snail shell graphics fly)`

A camera that flies, +y up. `steered` takes drags, W, A, S, D, Q, E, the
wheel and the exposure keys `[` and `]`; `flown` moves it by the time
elapsed. It starts back from a scene's box with `fly-over`, or where it is
put with `fly-at` and `fly-toward`; `fly-eye`, `fly-target`, `fly-fov` and
`fly-exposure` say where it is and how it sees, and `fly-camera` is the
rasterizer's camera. `upright` stands a scene whose up is another way. The
glTF viewer and the splats viewer share it.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/graphics/fly.sld)
