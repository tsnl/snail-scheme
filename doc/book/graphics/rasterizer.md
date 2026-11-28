# The forward renderer

Willowbank, The Last Mile, Siegework, the glTF viewer, offline stills and the white furnace draw with one forward renderer, `(snail shell graphics renderer)`. It keeps resources, each named by an ID it gives: meshes and the palettes of materials they draw with, sets of lights, environments and ground fields. Each frame is one `Scene` value naming them, and the renderer keeps nothing of it. All application drawing is written in Snail Scheme.

## A frame

The renderer draws into its own textures. A browser compositor samples the finished RGBA8 texture through a fullscreen triangle in the canvas format. The offline renderer can read that texture directly or export the linear RGBA16F lighting attachment. Changing the presentation format only changes the compositor. This follows the texture-first design of the earlier Python renderer. [Resin compositor](https://github.com/tsnl/resin/blob/966e3a6d4bb5a3b93a4df3d0a2ec0b6f36f9304d/src/zfw/compositor.py#L121-L146).

1. Draw three 1024² directional shadow cascades, when the frame casts shadows, and the camera depth prepass. A renderer whose frames cast none never makes the cascades full size. Each has a different view-projection. They share the vertex transform, alpha coverage, draw loop and single-sample pipelines. A 4× MSAA camera uses the same shaders compiled for four samples. The GPU clips the submitted triangles for each view.
2. Shade opaque draws into HDR with depth equality. The depth prepass allows grouping draw calls by material. Each glTF primitive has a vertex and index range and its material has one bind group.
3. Sort translucent primitives of every instance by the distance from the eye of the primitive's center under the instance's root, and blend them back to front with depth writes disabled. Double-sided convex shells draw their back faces first.
4. Resolve MSAA, tone-map in compute and run FXAA. Both games with a sky render at the canvas’s physical pixel dimensions. The pause menu selects 1× or 4× MSAA. The glTF viewer uses the 1 and 4 keys.

Every draw is of instances. A mesh has n ≥ 1 bones: bone 0 is its root, even for a mesh with no skin, and a skinned mesh's joint j is bone 1 + j. A scene draws k instances of a mesh by giving its k·n bones, each instance's in turn, and k material frame IDs. Each instance's record, a per-instance vertex attribute, names its first bone, its frame, its mesh's first skin influence and how many of the mesh's vertices come before the skinned ones. The vertex stage places a rigid vertex by the root and blends a skinned one's four joints by their weights, then turns its normal and tangent with the signed cofactors. A material frame is a tint, whose alpha scales the opacity, the region of the material's images the instance shows, and a glow that mixes toward the surface's own color, unlit. Each material has a table of frames; an instance's frame ID chooses from its materials' tables, so a sprite's cells, a fade or a color are frames, not renderer features. Bones, frames and skin influences are read-only storage beside the camera.

| glTF material | Depth and shadow maps | Forward color |
| --- | --- | --- |
| OPAQUE | Vertex-only for single-sided or two-sided geometry | Material group |
| MASK | The cutoff tests base texture alpha times material alpha, with the same UVs and sidedness as color | Material group |
| BLEND | No depth writes or shadow casting | Global painter order |

The debug glTF loader welds seam vertices and checks convexity, winding and connectivity for blended primitives when it creates the mesh. Release builds omit the construction check. Intersecting translucent primitives remain an ordering limitation. Meshes use ordinary indexed draws. [Broccoli reference](https://github.com/tsnl/broccoli).

## Lights and materials

The visible sky, nine diffuse spherical harmonic coefficients and a six-level prefiltered GGX cubemap come from the same environment. A generated library bakes the four times of day and the split-sum BRDF lookup. The directional sun or moon supplies direct light and filtered shadows. Shadow filtering compares neighboring depth texels and blends across cascade boundaries. The viewer can also prefilter a dropped Radiance HDR panorama. Press V to see each cascade’s actual depth texture.

Base color and emissive textures are decoded to linear light. Metallic and roughness use the blue and green channels. glTF occlusion uses red and its strength scales the indirect illumination. A packed ORM texture can supply all three. The city stores stationary point lights by ground cell and updates a separate list of moving headlights and taillights. Each source has a range, intensity and, for spotlights, a direction and cone. The village adds an evolving ground material and animated water normals. Texture compression and local irradiance probes are future work.

Siegework draws its unit shapes (`(snail shell graphics batches)`) as instances of a solid and a translucent mesh of each shape, sharing one palette of two matte white materials. Each item's color and glow, and its batch's opacity, is a material frame; newly explored ground is revealed a tile at a time by which tiles a frame draws. Its sun is a directional light that follows the camera, and its ambient light and background are one environment whose diffuse light is the ambient's and whose sky is the background color. It casts no shadows, so the renderer never makes its cascades full size.

## Measure and inspect

The white furnace measures glTF materials under a uniform environment using the same shaders as the games. Its central pixel reports the scene-linear material response and a background reference. A smooth white metal should return close to one. A rough white metal in this single-scattering GGX model returns about 0.307 at normal incidence. [Open the white furnace](../play/furnace/).

Render an asset locally with `./snail-scheme run --target node tools/render.scm scene=model.glb output=preview.png width=960 height=540`. Use `linear=film.rgba32f` for linear values, `cascade=0` through `cascade=2` for the shadow views, or `brdf=blinn-phong` for direct Blinn–Phong shading. The Blender comparison in `benches/render/compare.mjs` reads linear values from the same scene and camera. [Ride benchmark](../games/iygtw.md).

## Record and replay a scene

In `(snail shell graphics scene)`, a `ModelNode` references a glTF and a `GroupNode` places its children under a local transform. Each model brings its own geometry and materials. Repeated references share the source buffers and material images. `scene-geometry` produces the authored world coordinates. The viewer and offline tool enlarge a scene smaller than one unit as a whole when loading it for inspection. For example, a village scene can place two instances of the same tree beside a house.

```scheme
(GroupNode unit-matrix
  (list (ModelNode "house.glb")
        (GroupNode tree-by-gate (list (ModelNode "oak.glb")))
        (GroupNode tree-by-road (list (ModelNode "oak.glb")))))
```

The public `Renderer` keeps the device's forward context and the resources a frame names:

- `create-mesh!` uploads a glTF's geometry, with its own palette of materials and images or the palette of a mesh it `shares`, as each Last Mile sector shares the city's, and an optional skin. `create-scene-node!` makes one mesh of a scene graph. `set-mesh-frames!` sets each material's frames.
- `create-fixtures!` keeps lights binned into the ground grid for as long as frames place the same ones; `create-moving-lights!` keeps lights a frame places with one transform, such as a car's lamps, written every frame.
- `create-environment!` keeps a baked sky; `create-field!` keeps a ground field the ground materials read, which a program paints into (`field-plane`).

`render!` draws a `Scene`: the camera, size, MSAA samples, exposure and tone curve; the environment and the sun's direction; directional lights; shadows, shading and the cascade to inspect; the lights placed, each set with its transform; the ground field; and the draws, each a mesh with its instances' bones and frame IDs. The result is a texture. `present-render!` also composites it to a surface in the same submission. The renderer checks each draw: k·n bones, and frame IDs every material of the mesh has. This arrangement follows the resource and scene managers in [tsnl/graphics](https://github.com/tsnl/graphics/blob/a7ab5c8862c492aac37ce4953d154091d1fbe886/src/lib.rs#L42-L49).

A renderer accepts an optional ordinary `OutputPort` at construction. A file, an in-memory writer and the browser download adapter all use the port interface from `(snail core io)`. A new renderer can replay the stream from any `InputPort`. Each call returns the number of commands it ran and leaves the port at the next command.

```scheme
(define (recording-renderer (gpu Gpu) (out OutputPort)) (→ Renderer)
  (make-renderer gpu (new RendererConfig (trace (Some out)))))

;; Advance three commands, inspect the renderer, then finish the stream.
((● renderer replay) input (Some 3))
((● renderer replay) input (None))
```

Open the viewer, Willowbank, The Last Mile, Siegework or the furnace with `?trace=1`. Click **Download renderer.jsonl** to take a snapshot of all renderer operations so far. Capture uses extra memory and may stall a frame while reading back newly painted mud tiles. Recording stays disabled on the usual URL. The same API works offline.

```sh
./snail-scheme run --target node tools/render.scm scene=model.glb record=ride.jsonl output=original.png
./snail-scheme run --target node tools/render.scm replay=ride.jsonl output=replay.png
```

Each logical command begins with a versioned JSON object containing an operation, arguments and binary block lengths. The following JSON string lines carry the blocks in base64 chunks of up to 24 KiB of source data. A mesh's creation embeds its geometry, material definitions, texture bytes and any skin; a set of lights, an environment's baked bytes and a ground field's painted tiles follow as they are made. Each frame's command carries its `Scene`, serialized. The stream can replay offline after the original assets and game have gone away. `commands=N` stops the offline tool after N commands and writes the most recent completed frame if there is one.

## Why the path tracer was retired

A working wavefront tracer supported ReSTIR, SVGF, emissive triangles, and reference renders compared to Blender Cycles. In the Lantern Row benchmark at 1600×900, two paths per pixel and two bounces, the RTX 5090 spent 10.76 ms of its 15.80 ms median GPU frame traversing rays. The first-hit raster pass took 0.21 ms. Frame time and motion quality on laptop GPUs led us to replace the tracer. A future renderer may revisit it. The pull request and pinned source preserve the implementation and its measurements. [PR #947, replace path-tracer with simpler rasterizer](https://github.com/tsnl/snail-scheme/pull/947) · [Archived tracer](https://github.com/tsnl/snail-scheme/tree/07e831337bcedfad9e6763d77a80e3d1abb44ed0/src/snail/shell/graphics/trace) · [Archived validation and Blender comparisons](https://github.com/tsnl/snail-scheme/blob/07e831337bcedfad9e6763d77a80e3d1abb44ed0/doc/book/graphics/tracer.md).
