# The forward renderer

Willowbank, The Last Mile, Siegework, the glTF viewer, offline stills and the white furnace draw with one forward renderer, `(snail shell graphics renderer)`. A renderer makes the resources its frames draw, each made whole and never changed: meshes, sets of lights, directional lights and skies under names, and the palettes meshes draw with. Each frame is one `Renderer-Frame` value naming them, and the renderer keeps nothing of it. All application drawing is written in Snail Scheme.

## A frame

The renderer draws into its own textures. A browser compositor samples the finished RGBA8 texture through a fullscreen triangle in the canvas format. The offline renderer can read that texture directly or export the linear RGBA16F lighting attachment. Changing the presentation format only changes the compositor. This follows the texture-first design of the earlier Python renderer. [Resin compositor](https://github.com/tsnl/resin/blob/966e3a6d4bb5a3b93a4df3d0a2ec0b6f36f9304d/src/zfw/compositor.py#L121-L146).

1. Draw the key light's three shadow cascades, when it casts shadows, and the camera depth prepass. A directional light made to cast shadows owns its cascades, of the size it asks for; one that casts none has none. Each has a different view-projection. They share the vertex transform, alpha coverage, draw loop and single-sample pipelines. A 4× MSAA camera uses the same shaders compiled for four samples. The GPU clips the submitted triangles for each view.
2. Shade opaque draws into HDR with depth equality. The depth prepass allows grouping draw calls by material. Each glTF primitive has a vertex and index range and its material has one bind group.
3. Sort translucent primitives of every instance by the distance from the eye of the primitive's center under the instance's root, and blend them back to front with depth writes disabled. Double-sided convex shells draw their back faces first.
4. Resolve MSAA, tone-map in compute and run FXAA. Both games with a sky render at the canvas’s physical pixel dimensions. The pause menu selects 1× or 4× MSAA. The glTF viewer uses the 1 and 4 keys.

Every draw is of instances. A mesh has n ≥ 1 bones: bone 0 is its root, even for a mesh with no skin, and a skinned mesh's joint j is bone 1 + j. A scene draws k instances of a mesh by giving its k·n bones, each instance's in turn, and k material frame IDs. Each instance's record, a per-instance vertex attribute, names its first bone, its frame, its mesh's first skin influence and how many of the mesh's vertices come before the skinned ones. The vertex stage places a rigid vertex by the root and blends a skinned one's four joints by their weights, then turns its normal and tangent with the signed cofactors. A material frame is a tint, whose alpha scales the opacity, the region of the material's images the instance shows, and a glow that mixes toward the surface's own color, unlit. Each material has a table of frames; an instance's frame ID chooses from its materials' tables, so a sprite's cells, a fade or a color are frames, not renderer features. Bones, frames and skin influences are read-only storage beside the camera.

The glTF sampler returns a new pose for each animation sample. It carries
updated transforms and world matrices through the hierarchy in parent-first
order. For transparent meshes the checker welds equal positions, pairs
directed triangle edges and walks neighboring faces to verify connectivity
before checking convexity. These operations can share the input mesh with a
second animation or view.

| glTF material | Depth and shadow maps | Forward color |
| --- | --- | --- |
| OPAQUE | Vertex-only for single-sided or two-sided geometry | Material group |
| MASK | The cutoff tests base texture alpha times material alpha, with the same UVs and sidedness as color | Material group |
| BLEND | No depth writes or shadow casting | Global painter order |

The debug glTF loader welds seam vertices and checks convexity, winding and connectivity for blended primitives when it creates the mesh. Release builds omit the construction check. Intersecting translucent primitives remain an ordering limitation. Meshes use ordinary indexed draws. [Broccoli reference](https://github.com/tsnl/broccoli).

## Lights and materials

The visible sky, nine diffuse spherical harmonic coefficients and a six-level prefiltered GGX cubemap come from the same environment. A generated library bakes the four times of day and the split-sum BRDF lookup. The directional sun or moon supplies direct light and filtered shadows. Shadow filtering compares neighboring depth texels and blends across cascade boundaries. The viewer can also prefilter a dropped Radiance HDR panorama. Press V to see each cascade’s actual depth texture.

Base color and emissive textures are decoded to linear light. Metallic and roughness use the blue and green channels. glTF occlusion uses red and its strength scales the indirect illumination. A packed ORM texture can supply all three. The city stores stationary point lights by ground cell and updates a separate list of moving headlights and taillights. Each source has a range, intensity and, for spotlights, a direction and cone. The village adds animated water normals. Texture compression and local irradiance probes are future work.

Siegework (`(apps siegework draw)`) draws its unit shapes as instances of a solid and a translucent mesh of each shape, both drawing with one palette of two matte white materials. Each item's color and glow, at its batch's opacity, is a material frame: the palette's frames are every paint seen, opaque and at sixteen opacities, and a frame with a new paint disposes of the palette and shapes and makes them again. Newly explored ground is revealed a tile at a time by which tiles a frame draws. Its sun is a directional light that follows the camera and casts no shadow, and its ambient light and background are one sky whose diffuse light is the ambient's and whose radiance is the background color.

## Measure and inspect

The white furnace measures glTF materials under a uniform environment using the same shaders as the games. Its central pixel reports the scene-linear material response and a background reference. A smooth white metal should return close to one. A rough white metal in this single-scattering GGX model returns about 0.307 at normal incidence. [Open the white furnace](../play/furnace/).

Render an asset locally with `./snail-scheme run --target node tools/render.scm scene=model.glb output=preview.png width=960 height=540`. Use `linear=film.rgba32f` for linear values, `cascade=0` through `cascade=2` for the shadow views, or `brdf=blinn-phong` for direct Blinn–Phong shading. The Blender comparison in `benches/render/compare.mjs` reads linear values from the same scene and camera. [Ride benchmark](../games/iygtw.md).

## Record and replay a scene

In `(snail shell graphics gltf)`, a `Model-Node` references a glTF and a `Group-Node` places its children under a local transform. Each model brings its own geometry and materials. Repeated references share the source buffers and material images. `scene-geometry` produces the authored world coordinates. The viewer and offline tool enlarge a scene smaller than one unit as a whole when loading it for inspection. For example, a village scene can place two instances of the same tree beside a house.

```scheme
(Group-Node unit-matrix
  (list (Model-Node "house.glb")
        (Group-Node tree-by-gate (list (Model-Node "oak.glb")))
        (Group-Node tree-by-road (list (Model-Node "oak.glb")))))
```

A renderer keeps the pipelines, the geometry unpacker and the compositor of its device, and makes the resources its frames draw. Each is made under a name, but for a palette, whose handle meshes are made with:

- `create-gltf-palette!` and `create-palette!` make a palette: materials, the images they read, and each material's frames. `create-mesh!` uploads a glTF's geometry drawn with a palette, as each Last Mile sector draws with the city's, and an optional skin; `create-gltf-mesh!` makes a mesh with a palette of its own glTF's, and `create-scene-mesh!` one mesh of a scene graph.
- `create-light-set!` keeps `Fixtures`, binned into the ground grid for as long as frames place the same ones, or `Moving` lights a frame places with one transform, such as a car's lamps.
- `create-directional-light!` makes a directional light, and the cascades of its shadows when they are asked for. `create-sky!` keeps a baked sky.

Resources are made whole and never change: the one write a resource ever sees is `dispose!`, by the program, which lets its GPU objects go. Every holder names a resource through the same handle, whose one shared slot `dispose!` turns into a tombstone. The handle is an enum whose case the renderer does not export, so a holder reads its id and name with `handle-id` and `handle-name` and nothing else: it cannot make a handle, change one, or bring a tombstone back. Any later use of it fails, saying what was disposed: a frame naming it, or a mesh made with a disposed palette. Handles are never reused, so a dangling one always finds its tombstone. A mesh made with a palette of its own disposes of it with itself. A name whose resource was disposed may be given to a new one, so a program swaps what a name draws by disposing of the old and making the new; making a resource under a live name fails. Nothing locks a resource while a frame uses it: WebGPU keeps what a submitted frame reads until the GPU is done with it, so a program may dispose of a resource as soon as it has drawn its last frame. `release-renderer!` disposes of what is left.

```scheme
(let* ((r (make-renderer gpu (None)))
       (scene (create-gltf-mesh! r "scene" gltf read (None))))
  (create-directional-light! r "sun" (Some 1024))
  (create-sky! r "sky" (daylight-bytes 1))
  (render! r frame)                       ; names "scene", "sun" and "sky"
  (dispose! r scene)                      ; "scene" may now name another mesh
  (release-renderer! r))                  ; the sun and the sky go with it
```

`render!` draws a `Renderer-Frame`: the camera, size, MSAA samples, exposure and tone curve; the sky; the directional lights shining, each named with its direction and irradiance, the one casting shadows the key light; the shading and the cascade to inspect; the light sets placed, each with its transform; and the draws, each a mesh by name with its instances' bones and frame IDs. The result is a texture. `present-render!` also composites it to a surface in the same submission. The renderer checks each draw: k·n bones, and frame IDs every material of the mesh has. The renderer keeps every live palette's material frames in one frame table and every live skin's influences in one buffer, laid out again when a palette or a skinned mesh is made or disposed of, and each mesh holds its slots: its bound materials, each holding where its frames' span starts in the frame table, and where its skin's span starts in the influences. A frame's draw looks its name up once on the CPU; the GPU reads only indices and spans. This arrangement follows the resource and scene managers in [tsnl/graphics](https://github.com/tsnl/graphics/blob/a7ab5c8862c492aac37ce4953d154091d1fbe886/src/lib.rs#L42-L49).

A renderer made with a `Recording` records what it makes, as what each resource was made from, each disposal, and each frame it draws (`(snail shell graphics renderer)`). `recording-to` makes one of any port: a file, a `Byte-Writer` or the browser's download all write through it, and a recording that cannot be written fails the program. `replay!` draws a recording again from a `Buffered-Reader` over any port on another device, with a renderer that has made nothing yet: it makes and disposes of each resource as the recording did, under the same IDs, and draws each frame.

Open the viewer, Willowbank, The Last Mile, Siegework or the furnace with `?trace=1`. Click **Download renderer.jsonl** to take the recording so far. A recording keeps every resource's source in memory. Recording stays disabled on the usual URL. The same API works offline.

```sh
./snail-scheme run --target node tools/render.scm scene=model.glb record=ride.jsonl output=original.png
./snail-scheme run --target node tools/render.scm replay=ride.jsonl output=replay.png
```

Each entry begins with a versioned JSON object naming its kind, `resource` or `frame`, and its size. The following JSON string lines carry its bytes, the serialized change or frame, in base64 chunks of up to 24 KiB. A change is a resource made, with its ID and name and what it was made from, or a disposal of one by its ID: a palette's materials, image bytes and frames; a mesh's buffers, placements, skin and the ID of its palette; a light set; a directional light's cascade size; or a sky's baked bytes. The stream can replay offline after the original assets and game have gone away. `commands=N` stops the offline tool after N entries and writes the most recent completed frame if there is one.

## Why the path tracer was retired

A working wavefront tracer supported ReSTIR, SVGF, emissive triangles, and reference renders compared to Blender Cycles. In the Lantern Row benchmark at 1600×900, two paths per pixel and two bounces, the RTX 5090 spent 10.76 ms of its 15.80 ms median GPU frame traversing rays. The first-hit raster pass took 0.21 ms. Frame time and motion quality on laptop GPUs led us to replace the tracer. A future renderer may revisit it. The pull request and pinned source preserve the implementation and its measurements. [PR #947, replace path-tracer with simpler rasterizer](https://github.com/tsnl/snail-scheme/pull/947) · [Archived tracer](https://github.com/tsnl/snail-scheme/tree/07e831337bcedfad9e6763d77a80e3d1abb44ed0/src/snail/shell/graphics/trace) · [Archived validation and Blender comparisons](https://github.com/tsnl/snail-scheme/blob/07e831337bcedfad9e6763d77a80e3d1abb44ed0/doc/book/graphics/tracer.md).
