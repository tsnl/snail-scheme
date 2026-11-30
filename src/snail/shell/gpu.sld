;; WebGPU as a capability, `Gpu`, on the host's device, and a `Gpu` that
;; runs nothing and records what it was asked.
(define-library (snail shell gpu)
  (export
   Gpu
   Gpu-Handle
   unsafe-gpu-handle
   gpu-handle-id
   Gpu-Pipeline-Layout
   Pipeline-Layout-Object
   Binding-Kind
   Uniform-Binding
   Read-Storage
   Filter-Sampler
   Float-Texture
   Cube-Texture
   Depth-Array
   Unfilterable-Texture
   layout-binding-fields
   Gpu-Buffer
   Gpu-Texture
   Gpu-Texture-View
   Gpu-Sampler
   Gpu-Shader-Module
   Gpu-Render-Pipeline
   Gpu-Compute-Pipeline
   Gpu-Pipeline
   Render-Pipeline
   Compute-Pipeline
   Gpu-Bind-Group
   Gpu-Command-Encoder
   Gpu-Render-Pass
   Gpu-Compute-Pass
   Gpu-Command-Buffer
   Gpu-Query-Set
   Gpu-Object
   Buffer-Object
   Texture-Object
   View-Object
   Sampler-Object
   Module-Object
   Pipeline-Object
   Compute-Pipeline-Object
   Bind-Group-Object
   Query-Set-Object
   Image
   Device-Info
   Buffer-Usage
   Map-Read
   Copy-Src
   Copy-Dst
   Index
   Vertex
   Uniform
   Storage
   Indirect
   Query-Resolve
   Buffer-Descriptor
   Query-Set-Descriptor
   Timestamp-Writes
   Texture-Format
   R8-Unorm
   Rg8-Unorm
   Rgba8-Unorm
   Rgba8-Unorm-Srgb
   Bgra8-Unorm
   Bgra8-Unorm-Srgb
   R32-Uint
   Rgba32-Uint
   Rg16-Float
   R32-Float
   Rg32-Uint
   Rgba16-Float
   Rgba32-Float
   Rg11b10-Ufloat
   Depth24-Plus
   Depth32-Float
   texture-format-name
   texture-format-named
   Texture-Usage
   Texture-Copy-Src
   Texture-Copy-Dst
   Texture-Binding
   Storage-Binding
   Render-Attachment
   Texture-Descriptor
   Texture-Copy
   whole-texture
   Filter-Mode
   Nearest
   Linear
   Address-Mode
   Clamp-To-Edge
   Repeat
   Mirror-Repeat
   Sampler-Descriptor
   Shader-Module-Descriptor
   Vertex-Format
   Float32
   Float32x2
   Float32x3
   Float32x4
   Uint32
   Uint32x2
   Uint32x3
   Uint32x4
   Sint32
   Sint32x2
   Sint32x4
   Unorm8x4
   Vertex-Attribute
   Vertex-Step
   Per-Vertex
   Per-Instance
   Vertex-Buffer-Layout
   Blend-Factor
   Zero
   One
   Src
   One-Minus-Src
   Src-Alpha
   One-Minus-Src-Alpha
   Dst
   One-Minus-Dst
   Dst-Alpha
   One-Minus-Dst-Alpha
   Blend-Operation
   Add
   Subtract
   Reverse-Subtract
   Min
   Max
   Blend-Component
   Blend
   over
   Color-Target
   Fragment-State
   Topology
   Point-List
   Line-List
   Line-Strip
   Triangle-List
   Triangle-Strip
   Cull-Mode
   Cull-None
   Cull-Front
   Cull-Back
   Compare-Function
   Compare-Never
   Compare-Less
   Compare-Equal
   Compare-Less-Equal
   Compare-Greater
   Compare-Not-Equal
   Compare-Greater-Equal
   Compare-Always
   Depth-State
   Render-Pipeline-Descriptor
   Compute-Pipeline-Descriptor
   View-Dimension
   View-2d
   View-2d-Array
   View-Cube
   Texture-View-Descriptor
   view-of
   layer-view
   array-view
   Bind-Group-Entry
   Buffer-Entry
   Texture-Entry
   Sampler-Entry
   Bind-Group-Descriptor
   Color
   Color-Load
   Clear
   Keep
   Depth-Load
   Clear-Depth
   Keep-Depth
   Read-Only-Depth
   Color-Attachment
   Depth-Attachment
   Render-Pass-Descriptor
   Index-Format
   Uint16-Index
   Uint32-Index
   submit-timed
   elapsed-seconds
   Field
   Word
   Text
   fields-bytes
   fields-text
   buffer-fields
   texture-fields
   view-fields
   sampler-fields
   module-fields
   pipeline-fields
   compute-pipeline-fields
   query-set-fields
   bind-group-fields
   view-dimension-name
   buffer-usage-bits
   texture-usage-bits
   host-gpu
   with-recorded-gpu)
  (import
   (snail core base)
   (only (snail core io) Host)
   (only (snail core task) through-host)
   (prefix (snail runtime gpu) host-))
  (begin

    ;; ---- WebGPU ----

    ;; WebGPU as a capability: a `Gpu` mirrors WebGPU's own operations and
    ;; descriptors, so code that uses it reads like WebGPU, and a `Gpu`
    ;; parameter says exactly which functions touch the device. A `Gpu` is a
    ;; record of those operations, so its maker decides what the calls do:
    ;; `host-gpu`, last below, runs them on the host's device, the page's or
    ;; Dawn's on Node, and `with-recorded-gpu` in (snail shell gpu)
    ;; records them, for testing a library without one.
    ;;
    ;; It is WebGPU itself, without bookkeeping: a handle is the id of an
    ;; object the host holds, made by each `create-...` call and kept as long as
    ;; the program keeps using it, across frames. `destroy` lets an object go
    ;; at the next `submit`, after the commands that use it: a buffer's or
    ;; texture's memory is freed, as WebGPU's `destroy` does, and the host
    ;; forgets any other kind, as JavaScript's collector would. An
    ;; encoder, a pass and a command buffer go once used, at `finish`,
    ;; `end-pass` (or `end-compute-pass`) and `submit`, and the canvas's
    ;; texture and its views at the
    ;; next `current-texture`. Misuse is reported by WebGPU's own validation.
    ;; `work-done` waits until the device has done what was submitted, as
    ;; `onSubmittedWorkDone` does: a frame loop whose frames cost the device
    ;; more than a display frame waits on the last one, so frames do not
    ;; queue up without bound.
    ;;
    ;; A descriptor crosses to the host as a list of fields, words and texts in
    ;; a fixed order per kind ("Descriptors as fields" below), staged as bytes
    ;; that host/browser/gpu.mjs reads with a DataView into the dictionary
    ;; WebGPU takes. Every other command crosses as a call with scalar
    ;; arguments.

    ;; ---- Handles ----

    ;; Each handle is the id of an object the host holds, of the kind its
    ;; type names. Its case is not exported, so a program holds and passes
    ;; a handle but neither reads, changes nor makes one: a buffer reaches
    ;; that buffer and no other. A `Gpu`'s maker, as `host-gpu` below and
    ;; the recording one in (snail shell gpu) are, makes them with
    ;; `unsafe-gpu-handle`, which trusts its caller to name an object the
    ;; host holds, and reads them with `gpu-handle-id`.
    (enum (Gpu-Handle K)
      (Handle-Of
       ((id I32))))

    (define (unsafe-gpu-handle (id I32)) (→ (Gpu-Handle K)) (∀ (K))
      (Handle-Of id))

    (define (gpu-handle-id (handle (Gpu-Handle K))) (→ I32) (∀ (K))
      (match handle
        ((Handle-Of id) id)))


    (enum Pipeline-Layout-Kind)
    (type Gpu-Pipeline-Layout (Gpu-Handle Pipeline-Layout-Kind))
    ;; Groups list their bindings in numeric order. Uniform and read-only
    ;; storage buffers may be read by either graphics stage, as a vertex
    ;; stage reads an instance's bones. Sampled textures belong to fragments.
    (enum Binding-Kind
      (Uniform-Binding)
      (Filter-Sampler)
      (Float-Texture)
      (Cube-Texture)
      (Depth-Array)
      (Unfilterable-Texture)
      (Read-Storage))
    (define (binding-code (kind Binding-Kind)) (→ I32)
      (match kind ((Uniform-Binding) 0) ((Filter-Sampler) 1) ((Float-Texture) 2)
             ((Cube-Texture) 3) ((Depth-Array) 4) ((Unfilterable-Texture) 5) ((Read-Storage) 6)))
    (define (layout-binding-fields (label String) (groups (List (List Binding-Kind))))
      (→ (List Field))
      (Cons (Text label) (counted groups (lambda (bindings)
                                           (counted bindings
                                                    (lambda (binding)
                                                      (list (word (binding-code binding)))))))))
    (enum Buffer-Kind)
    (type Gpu-Buffer (Gpu-Handle Buffer-Kind))

    (enum Texture-Kind)
    (type Gpu-Texture (Gpu-Handle Texture-Kind))

    (enum Texture-View-Kind)
    (type Gpu-Texture-View (Gpu-Handle Texture-View-Kind))

    (enum Sampler-Kind)
    (type Gpu-Sampler (Gpu-Handle Sampler-Kind))

    (enum Shader-Module-Kind)
    (type Gpu-Shader-Module (Gpu-Handle Shader-Module-Kind))

    (enum Render-Pipeline-Kind)
    (type Gpu-Render-Pipeline (Gpu-Handle Render-Pipeline-Kind))

    (enum Compute-Pipeline-Kind)
    (type Gpu-Compute-Pipeline (Gpu-Handle Compute-Pipeline-Kind))

    ;; A pipeline of either kind, whose layout a bind group takes.
    (enum Gpu-Pipeline
      (Render-Pipeline ((pipeline Gpu-Render-Pipeline)))
      (Compute-Pipeline ((pipeline Gpu-Compute-Pipeline))))

    (enum Bind-Group-Kind)
    (type Gpu-Bind-Group (Gpu-Handle Bind-Group-Kind))

    (enum Command-Encoder-Kind)
    (type Gpu-Command-Encoder (Gpu-Handle Command-Encoder-Kind))

    (enum Render-Pass-Kind)
    (type Gpu-Render-Pass (Gpu-Handle Render-Pass-Kind))

    (enum Compute-Pass-Kind)
    (type Gpu-Compute-Pass (Gpu-Handle Compute-Pass-Kind))

    (enum Command-Buffer-Kind)
    (type Gpu-Command-Buffer (Gpu-Handle Command-Buffer-Kind))

    (enum Query-Set-Kind)
    (type Gpu-Query-Set (Gpu-Handle Query-Set-Kind))

    ;; What `destroy` lets go.
    (enum Gpu-Object
      (Pipeline-Layout-Object ((layout Gpu-Pipeline-Layout)))
      (Buffer-Object ((buffer Gpu-Buffer)))
      (Texture-Object ((texture Gpu-Texture)))
      (View-Object ((view Gpu-Texture-View)))
      (Sampler-Object ((sampler Gpu-Sampler)))
      (Module-Object ((module Gpu-Shader-Module)))
      (Pipeline-Object ((pipeline Gpu-Render-Pipeline)))
      (Compute-Pipeline-Object ((pipeline Gpu-Compute-Pipeline)))
      (Bind-Group-Object ((group Gpu-Bind-Group)))
      (Query-Set-Object ((query-set Gpu-Query-Set))))

    ;; A decoded image: an rgba8unorm texture of its size.
    (record Image
      ((texture Gpu-Texture)
       (width I32)
       (height I32)))

    ;; The device a program was given: the canvas's preferred format, and
    ;; the optional features it has beyond the baseline.
    (record Device-Info
      ((format Texture-Format)
       (features (List String))
       (storage-binding-size I32)))

    ;; ---- Buffers ----

    (enum Buffer-Usage
      (Map-Read)
      (Copy-Src)
      (Copy-Dst)
      (Index)
      (Vertex)
      (Uniform)
      (Storage)
      (Indirect)
      (Query-Resolve))

    ;; A label names an object in WebGPU's messages.
    (record Buffer-Descriptor
      ((label String)
       (size I32)
       (usage (List Buffer-Usage))))

    ;; GPUBufferUsage's bits.

    (define (buffer-usage-bit (usage Buffer-Usage)) (→ I32)
      (match usage
        ((Map-Read) 1)
        ((Copy-Src) 4)
        ((Copy-Dst) 8)
        ((Index) 16)
        ((Vertex) 32)
        ((Uniform) 64)
        ((Storage) 128)
        ((Indirect) 256)
        ((Query-Resolve) 512)))

    (define (buffer-usage-bits (usages (List Buffer-Usage))) (→ I32)
      (fold-left i32-or 0 (map buffer-usage-bit usages)))

    ;; ---- Textures ----

    (enum Texture-Format
      (R8-Unorm)
      (Rg8-Unorm)
      (Rgba8-Unorm)
      (Rgba8-Unorm-Srgb)
      (Bgra8-Unorm)
      (Bgra8-Unorm-Srgb)
      (R32-Uint)
      (Rgba32-Uint)
      (Rg16-Float)
      (R32-Float)
      (Rg32-Uint)
      (Rgba16-Float)
      (Rgba32-Float)
      (Rg11b10-Ufloat)
      (Depth24-Plus)
      (Depth32-Float))

    (define (texture-format-name (format Texture-Format)) (→ String)
      (match format
        ((R8-Unorm) "r8unorm")
        ((Rg8-Unorm) "rg8unorm")
        ((Rgba8-Unorm) "rgba8unorm")
        ((Rgba8-Unorm-Srgb) "rgba8unorm-srgb")
        ((Bgra8-Unorm) "bgra8unorm")
        ((Bgra8-Unorm-Srgb) "bgra8unorm-srgb")
        ((R32-Uint) "r32uint")
        ((Rgba32-Uint) "rgba32uint")
        ((Rg16-Float) "rg16float")
        ((R32-Float) "r32float")
        ((Rg32-Uint) "rg32uint")
        ((Rgba16-Float) "rgba16float")
        ((Rgba32-Float) "rgba32float")
        ((Rg11b10-Ufloat) "rg11b10ufloat")
        ((Depth24-Plus) "depth24plus")
        ((Depth32-Float) "depth32float")))

    ;; The canvas's preferred format is one of the two WebGPU allows.

    (define (texture-format-named (name String)) (→ Texture-Format)
      (cond ((= name "bgra8unorm") (Bgra8-Unorm))
            ((= name "rgba8unorm") (Rgba8-Unorm))
            (else (panic (string-append "gpu: unexpected canvas format " name)))))

    (enum Texture-Usage
      (Texture-Copy-Src)
      (Texture-Copy-Dst)
      (Texture-Binding)
      (Storage-Binding)
      (Render-Attachment))

    ;; GPUTextureUsage's bits.

    (define (texture-usage-bit (usage Texture-Usage)) (→ I32)
      (match usage
        ((Texture-Copy-Src) 1)
        ((Texture-Copy-Dst) 2)
        ((Texture-Binding) 4)
        ((Storage-Binding) 8)
        ((Render-Attachment) 16)))

    (define (texture-usage-bits (usages (List Texture-Usage))) (→ I32)
      (fold-left i32-or 0 (map texture-usage-bit usages)))

    ;; A 2D texture of `layers` layers, each with `mips` levels.
    (record Texture-Descriptor
      ((label String)
       (width I32)
       (height I32)
       (layers I32)
       (mips I32)
       (format Texture-Format)
       (usage (List Texture-Usage))))

    ;; Where a copy starts in a texture: a level, a corner and a layer.
    (record Texture-Copy
      ((texture Gpu-Texture)
       (mip I32)
       (x I32)
       (y I32)
       (layer I32)))

    (define (whole-texture (texture Gpu-Texture)) (→ Texture-Copy)
      (new Texture-Copy (texture texture) (mip 0) (x 0) (y 0) (layer 0)))

    ;; ---- Samplers and shaders ----

    (enum Filter-Mode
      (Nearest)
      (Linear))

    (enum Address-Mode
      (Clamp-To-Edge)
      (Repeat)
      (Mirror-Repeat))

    (record Sampler-Descriptor
      ((label String)
       (mag-filter Filter-Mode)
       (min-filter Filter-Mode)
       (mipmap-filter Filter-Mode)
       (address Address-Mode)))

    (record Shader-Module-Descriptor
      ((label String)
       (code String)))

    ;; ---- Render pipelines ----

    (enum Vertex-Format
      (Float32)
      (Float32x2)
      (Float32x3)
      (Float32x4)
      (Uint32)
      (Uint32x2)
      (Uint32x3)
      (Uint32x4)
      (Sint32)
      (Sint32x2)
      (Sint32x4)
      (Unorm8x4))

    (record Vertex-Attribute
      ((format Vertex-Format)
       (offset I32)
       (location I32)))

    (enum Vertex-Step
      (Per-Vertex)
      (Per-Instance))

    (record Vertex-Buffer-Layout
      ((stride I32)
       (step Vertex-Step)
       (attributes (List Vertex-Attribute))))

    (enum Blend-Factor
      (Zero)
      (One)
      (Src)
      (One-Minus-Src)
      (Src-Alpha)
      (One-Minus-Src-Alpha)
      (Dst)
      (One-Minus-Dst)
      (Dst-Alpha)
      (One-Minus-Dst-Alpha))

    (enum Blend-Operation
      (Add)
      (Subtract)
      (Reverse-Subtract)
      (Min)
      (Max))

    (record Blend-Component
      ((operation Blend-Operation)
       (source Blend-Factor)
       (destination Blend-Factor)))

    (record Blend
      ((color Blend-Component)
       (alpha Blend-Component)))

    ;; The usual blend of a translucent color over what is there.
    (define over (→ Blend)
      (new Blend
        (color (new Blend-Component
                 (operation (Add))
                 (source (Src-Alpha))
                 (destination (One-Minus-Src-Alpha))))
        (alpha
         (new Blend-Component
           (operation (Add))
           (source (One))
           (destination (One-Minus-Src-Alpha))))))

    (record Color-Target
      ((format Texture-Format)
       (blend (Option Blend))))

    ;; A target that is None leaves its location without one, as WebGPU's
    ;; null target does: the shader's output there is dropped.
    (record Fragment-State
      ((entry String)
       (targets (List (Option Color-Target)))))

    (enum Topology
      (Point-List)
      (Line-List)
      (Line-Strip)
      (Triangle-List)
      (Triangle-Strip))

    (enum Cull-Mode
      (Cull-None)
      (Cull-Front)
      (Cull-Back))

    (enum Compare-Function
      (Compare-Never)
      (Compare-Less)
      (Compare-Equal)
      (Compare-Less-Equal)
      (Compare-Greater)
      (Compare-Not-Equal)
      (Compare-Greater-Equal)
      (Compare-Always))

    (record Depth-State
      ((format Texture-Format)
       (write Bool)
       (compare Compare-Function)))

    ;; A pipeline's layout is WebGPU's "auto": its bind groups are made
    ;; against it, by group index.
    (record Render-Pipeline-Descriptor
      ((label String)
       (module Gpu-Shader-Module)
       (vertex-entry String)
       (buffers (List Vertex-Buffer-Layout))
       (fragment (Option Fragment-State))
       (topology Topology)
       (cull Cull-Mode)
       (depth (Option Depth-State))))

    ;; A compute pipeline: its module's entry point, with an "auto" layout.
    (record Compute-Pipeline-Descriptor
      ((label String)
       (module Gpu-Shader-Module)
       (entry String)))

    ;; ---- Bind groups ----

    (enum View-Dimension
      (View-2d)
      (View-2d-Array) (View-Cube))

    ;; A view of some of a texture's levels and layers; `layers` 0 is every
    ;; layer from `base-layer` on.
    (record Texture-View-Descriptor
      ((dimension View-Dimension)
       (base-mip I32)
       (mips I32)
       (base-layer I32)
       (layers I32)))

    ;; A view of the first `mips` levels of layer 0.

    (define (view-of (gpu Gpu) (texture Gpu-Texture) (mips I32)) (→ Gpu-Texture-View)
      ((● gpu create-view) texture
       (new Texture-View-Descriptor
         (dimension (View-2d))
         (base-mip 0)
         (mips mips)
         (base-layer 0)
         (layers 1))))

    ;; A texture's whole array, at its first level.

    (define (array-view (gpu Gpu) (texture Gpu-Texture)) (→ Gpu-Texture-View)
      ((● gpu create-view) texture
       (new Texture-View-Descriptor
         (dimension (View-2d-Array))
         (base-mip 0)
         (mips 1)
         (base-layer 0)
         (layers 0))))

    (define (layer-view (gpu Gpu) (texture Gpu-Texture) (layer I32)) (→ Gpu-Texture-View)
      ((● gpu create-view) texture
       (new Texture-View-Descriptor
         (dimension (View-2d))
         (base-mip 0)
         (mips 1)
         (base-layer layer)
         (layers 1))))

    ;; A buffer's size 0 binds the rest of it.
    (enum Bind-Group-Entry
      (Buffer-Entry ((binding I32) (buffer Gpu-Buffer) (offset I32) (size I32)))
      (Texture-Entry ((binding I32) (view Gpu-Texture-View)))
      (Sampler-Entry ((binding I32) (sampler Gpu-Sampler))))

    (record Bind-Group-Descriptor
      ((label String)
       (pipeline Gpu-Pipeline)
       (group I32)
       (entries (List Bind-Group-Entry))))

    ;; ---- Render passes ----

    (record Color
      ((red F64)
       (green F64)
       (blue F64)
       (alpha F64)))

    (enum Color-Load
      (Clear ((color Color)))
      (Keep))

    ;; A read-only depth attachment neither loads nor stores, and its
    ;; attachment's `store` is ignored: the pass tests against it and may
    ;; sample it as a texture too.
    (enum Depth-Load
      (Clear-Depth ((depth F64)))
      (Keep-Depth)
      (Read-Only-Depth))

    (record Color-Attachment
      ((resolve (Option Gpu-Texture-View))
       (view Gpu-Texture-View)
       (load Color-Load)
       (store Bool)))

    (record Depth-Attachment
      ((view Gpu-Texture-View)
       (load Depth-Load)
       (store Bool)))

    ;; A color attachment that is None leaves its location empty, matching
    ;; a pipeline's None target there.
    (record Render-Pass-Descriptor
      ((colors (List (Option Color-Attachment)))
       (depth (Option Depth-Attachment))))

    (enum Index-Format
      (Uint16-Index)
      (Uint32-Index))

    ;; ---- Timestamps ----

    ;; A set of `count` timestamps, WebGPU's query set of type "timestamp",
    ;; which needs the device's `timestamp-query` feature (Device-Info's
    ;; `features`). A pass begun with timestamp writes, WebGPU's
    ;; `timestampWrites`, writes the device's time in nanoseconds into
    ;; query `beginning` as it starts and into `end` as it ends;
    ;; `resolve-query-set` copies queries into a buffer made with
    ;; `Query-Resolve`, eight bytes each, an unsigned count little-endian.
    ;; Only the difference of two times from one device means anything, and
    ;; a host may round them: browsers do, to 100 microseconds, unless their
    ;; WebGPU developer features are on.
    (record Query-Set-Descriptor
      ((label String)
       (count I32)))

    (record Timestamp-Writes
      ((query-set Gpu-Query-Set)
       (beginning I32)
       (end I32)))

    ;; Submits the encoder with queries 0 to `count` resolved after its
    ;; commands, and reads their times back, eight bytes each.
    (define (submit-timed (gpu Gpu)
                          (encoder Gpu-Command-Encoder)
                          (queries Gpu-Query-Set)
                          (count I32))
      (→ Bytes)
      (let ((resolved ((● gpu create-buffer)
                       (new Buffer-Descriptor
                         (label "timestamps")
                         (size (* 8 count))
                         (usage (list (Query-Resolve) (Copy-Src))))))
            (readback ((● gpu create-buffer)
                       (new Buffer-Descriptor
                         (label "timestamps/readback")
                         (size (* 8 count))
                         (usage (list (Map-Read) (Copy-Dst)))))))
        ((● gpu resolve-query-set) encoder queries 0 count resolved 0)
        ((● gpu copy-buffer-to-buffer) encoder resolved 0 readback 0 (* 8 count))
        ((● gpu submit) (list ((● gpu finish) encoder)))
        (let ((times ((● gpu read-buffer) readback 0 (* 8 count))))
          ((● gpu destroy) (Buffer-Object resolved))
          ((● gpu destroy) (Buffer-Object readback))
          times)))

    ;; The seconds from query `beginning` to query `end` of the times read.
    (define (elapsed-seconds (times Bytes) (beginning I32) (end I32)) (→ F64)
      (/ (i64->f64 (- (timestamp-at times end) (timestamp-at times beginning))) 1000000000.0))

    (define (timestamp-at (times Bytes) (query I32)) (→ I64)
      (fold-right (lambda (k total)
                    (+ (* total 256)
                       (i32->i64 (u8->i32 (array-ref times (+ (* 8 (i32->i64 query)) k))))))
                  0
                  (iota 8)))

    ;; ---- The capability ----

    ;; `request-device` asks the page for its device once, and every other
    ;; operation needs it; asking again opens another device, which owns
    ;; none of the objects made so far. `storage-binding-size` answers the
    ;; most bytes the device binds as storage, without asking again: a
    ;; buffer bound whole holds no more. Offsets and sizes are in bytes. `write-texture`
    ;; takes a copy's start, the bytes of a row, the width and height
    ;; copied, and the texels. `decode-image` decodes an encoded image into
    ;; a texture of its own, or nothing when the bytes are no image the
    ;; host decodes. `read-buffer` waits until the buffer, made with
    ;; `Map-Read`, can be read, and answers the bytes asked for.
    ;; `current-texture` is the canvas's texture for this frame, sized to
    ;; the canvas's pixels on the screen, and its size. The timed ways of
    ;; beginning a pass take the timestamp writes WebGPU's pass descriptor
    ;; may hold.
    (record Gpu
      ((request-device (Fn → Device-Info))
       (storage-binding-size (Fn → I32))
       (create-buffer (Fn Buffer-Descriptor → Gpu-Buffer))
       (write-buffer (Fn Gpu-Buffer I32 Bytes → Unit))
       (read-buffer (Fn Gpu-Buffer I32 I32 → Bytes))
       (create-multisample-texture (Fn I32 Texture-Descriptor → Gpu-Texture))
       (create-layout (Fn String (List (List Binding-Kind)) → Gpu-Pipeline-Layout))
       (create-raster-pipeline
        (Fn Gpu-Pipeline-Layout I32 Render-Pipeline-Descriptor → Gpu-Render-Pipeline))
       (create-texture (Fn Texture-Descriptor → Gpu-Texture))
       (create-view (Fn Gpu-Texture Texture-View-Descriptor → Gpu-Texture-View))
       (write-texture (Fn Texture-Copy I32 I32 I32 Bytes → Unit))
       (decode-image (Fn Bytes → (Option Image)))
       (create-sampler (Fn Sampler-Descriptor → Gpu-Sampler))
       (create-shader-module (Fn Shader-Module-Descriptor → Gpu-Shader-Module))
       (create-render-pipeline (Fn Render-Pipeline-Descriptor → Gpu-Render-Pipeline))
       (create-bind-group (Fn Bind-Group-Descriptor → Gpu-Bind-Group))
       (create-command-encoder (Fn → Gpu-Command-Encoder))
       (copy-buffer-to-buffer (Fn Gpu-Command-Encoder Gpu-Buffer I32 Gpu-Buffer I32 I32 → Unit))
       (copy-texture-to-buffer
        (Fn Gpu-Command-Encoder Texture-Copy Gpu-Buffer I32 I32 I32 I32 → Unit))
       (copy-texture-to-texture (Fn Gpu-Command-Encoder Texture-Copy Texture-Copy I32 I32 → Unit))
       (begin-render-pass (Fn Gpu-Command-Encoder Render-Pass-Descriptor → Gpu-Render-Pass))
       (set-pipeline (Fn Gpu-Render-Pass Gpu-Render-Pipeline → Unit))
       (set-bind-group (Fn Gpu-Render-Pass I32 Gpu-Bind-Group → Unit))
       (set-vertex-buffer (Fn Gpu-Render-Pass I32 Gpu-Buffer I32 → Unit))
       (set-index-buffer (Fn Gpu-Render-Pass Gpu-Buffer Index-Format I32 → Unit))
       (set-scissor-rect (Fn Gpu-Render-Pass I32 I32 I32 I32 → Unit))
       (draw (Fn Gpu-Render-Pass I32 I32 I32 I32 → Unit))
       (draw-indexed (Fn Gpu-Render-Pass I32 I32 I32 I32 I32 → Unit))
       (draw-indexed-indirect (Fn Gpu-Render-Pass Gpu-Buffer I32 → Unit))
       (end-pass (Fn Gpu-Render-Pass → Unit))
       (create-compute-pipeline (Fn Compute-Pipeline-Descriptor → Gpu-Compute-Pipeline))
       (begin-compute-pass (Fn Gpu-Command-Encoder → Gpu-Compute-Pass))
       (begin-timed-compute-pass (Fn Gpu-Command-Encoder Timestamp-Writes → Gpu-Compute-Pass))
       (begin-timed-render-pass
        (Fn Gpu-Command-Encoder Render-Pass-Descriptor Timestamp-Writes → Gpu-Render-Pass))
       (create-query-set (Fn Query-Set-Descriptor → Gpu-Query-Set))
       (resolve-query-set (Fn Gpu-Command-Encoder Gpu-Query-Set I32 I32 Gpu-Buffer I32 → Unit))
       (set-compute-pipeline (Fn Gpu-Compute-Pass Gpu-Compute-Pipeline → Unit))
       (set-compute-bind-group (Fn Gpu-Compute-Pass I32 Gpu-Bind-Group → Unit))
       (dispatch-workgroups (Fn Gpu-Compute-Pass I32 I32 I32 → Unit))
       (dispatch-workgroups-indirect (Fn Gpu-Compute-Pass Gpu-Buffer I32 → Unit))
       (end-compute-pass (Fn Gpu-Compute-Pass → Unit))
       (finish (Fn Gpu-Command-Encoder → Gpu-Command-Buffer))
       (submit (Fn (List Gpu-Command-Buffer) → Unit))
       (work-done (Fn → Unit))
       (current-texture (Fn → Image))
       (destroy (Fn Gpu-Object → Unit))))

    ;; ---- Descriptors as fields ----

    ;; A descriptor field: a 32-bit word, or a text. A text crosses as its
    ;; UTF-8 length and bytes, padded to a word; an object a descriptor
    ;; names is its id, a word; an enum value is WebGPU's name for it, a
    ;; text; an optional part is a word, 1 when present, before it. Every
    ;; descriptor but a view's begins with its label.
    (enum Field
      (Word ((value I32)))
      (Text ((value String))))

    ;; The fields as the host reads them: words little-endian.

    (define (fields-bytes (fields (List Field))) (→ Bytes)
      (joined (map field-bytes fields)))

    (define (field-bytes (field Field)) (→ Bytes)
      (match field
        ((Word value) (word-bytes value))
        ((Text value)
         (let ((text (string->utf8 value)))
           (joined (list (word-bytes (i64->i32 (array-length text)))
                         text
                         (make-array (modulo (- 0 (array-length text)) 4) (i32->u8 0))))))))

    ;; Byte arrays end to end, in a fresh array.

    (define (joined (pieces (List Bytes))) (→ Bytes)
      (let ((bytes (make-array
                    (fold-left
                     (lambda (total piece) (+ total (array-length piece)))
                     0
                     pieces)
                    (i32->u8 0))))
        (fold-left (lambda (at piece)
                     (array-copy!
                      bytes
                      at
                      piece
                      0
                      (array-length piece))
                     (+ at (array-length piece)))
                   0
                   pieces)
        bytes))

    (define (word-bytes (value I32)) (→ Bytes)
      (array-generate 4
                      (lambda (index)
                        (i32->u8
                         (i32-and (i32-shift-right/logical value (i64->i32 (* 8 index))) 255)))))

    ;; The fields as words of text, as the recorder notes them.

    (define (fields-text (fields (List Field))) (→ String)
      (string-join (map (lambda (field)
                          (match field
                            ((Word value) (repr value))
                            ((Text value) value)))
                        fields)
                   " "))

    (define (word (value I32)) (→ Field) (Word value))

    (define (flag (value Bool)) (→ Field) (Word (if value 1 0)))

    ;; Size, usage.

    (define (buffer-fields (descriptor Buffer-Descriptor)) (→ (List Field))
      (list (Text (● descriptor label))
            (word (● descriptor size))
            (word (buffer-usage-bits (● descriptor usage)))))

    ;; Width, height, layers, levels, format, usage.

    (define (texture-fields (descriptor Texture-Descriptor)) (→ (List Field))
      (list (Text (● descriptor label))
            (word (● descriptor width))
            (word (● descriptor height))
            (word (● descriptor layers))
            (word (● descriptor mips))
            (Text (texture-format-name (● descriptor format)))
            (word (texture-usage-bits (● descriptor usage)))))

    (define (filter-name (mode Filter-Mode)) (→ String)
      (match mode
        ((Nearest) "nearest")
        ((Linear) "linear")))

    (define (address-name (mode Address-Mode)) (→ String)
      (match mode
        ((Clamp-To-Edge) "clamp-to-edge")
        ((Repeat) "repeat")
        ((Mirror-Repeat) "mirror-repeat")))

    ;; Magnification, minification and mipmap filters, and the address mode
    ;; across and down.

    (define (sampler-fields (descriptor Sampler-Descriptor)) (→ (List Field))
      (list (Text (● descriptor label))
            (Text (filter-name (● descriptor mag-filter)))
            (Text (filter-name (● descriptor min-filter)))
            (Text (filter-name (● descriptor mipmap-filter)))
            (Text (address-name (● descriptor address)))))

    ;; The WGSL code.

    (define (module-fields (descriptor Shader-Module-Descriptor)) (→ (List Field))
      (list (Text (● descriptor label)) (Text (● descriptor code))))

    (define (vertex-format-name (format Vertex-Format)) (→ String)
      (match format
        ((Float32) "float32")
        ((Float32x2) "float32x2")
        ((Float32x3) "float32x3")
        ((Float32x4) "float32x4")
        ((Uint32) "uint32")
        ((Uint32x2) "uint32x2")
        ((Uint32x3) "uint32x3")
        ((Uint32x4) "uint32x4")
        ((Sint32) "sint32")
        ((Sint32x2) "sint32x2")
        ((Sint32x4) "sint32x4")
        ((Unorm8x4) "unorm8x4")))

    ;; A count, then each item's fields.

    (define (counted (items (List T)) (fields-of (Fn T → (List Field)))) (→ (List Field)) (∀ (T))
      (Cons (word (i64->i32 (length items))) (concatenate (map fields-of items))))

    ;; Stride, step mode, then each attribute's format, offset and location.

    (define (layout-fields (layout Vertex-Buffer-Layout)) (→ (List Field))
      (Cons (word (● layout stride))
            (Cons (Text (match (● layout step)
                          ((Per-Vertex) "vertex")
                          ((Per-Instance) "instance")))
                  (counted (● layout attributes)
                           (lambda (attribute)
                             (list (Text (vertex-format-name (● attribute format)))
                                   (word (● attribute offset))
                                   (word (● attribute location))))))))

    (define (factor-name (factor Blend-Factor)) (→ String)
      (match factor
        ((Zero) "zero")
        ((One) "one")
        ((Src) "src")
        ((One-Minus-Src) "one-minus-src")
        ((Src-Alpha) "src-alpha")
        ((One-Minus-Src-Alpha) "one-minus-src-alpha")
        ((Dst) "dst")
        ((One-Minus-Dst) "one-minus-dst")
        ((Dst-Alpha) "dst-alpha")
        ((One-Minus-Dst-Alpha) "one-minus-dst-alpha")))

    (define (operation-name (operation Blend-Operation)) (→ String)
      (match operation
        ((Add) "add")
        ((Subtract) "subtract")
        ((Reverse-Subtract) "reverse-subtract")
        ((Min) "min")
        ((Max) "max")))

    ;; Operation, source factor, destination factor.

    (define (component-fields (component Blend-Component)) (→ (List Field))
      (list (Text (operation-name (● component operation)))
            (Text (factor-name (● component source)))
            (Text (factor-name (● component destination)))))

    ;; Format, then the blend's color and alpha components if it has one.

    ;; A target is a word, 1 when present, before its fields.

    (define (optional-target-fields (target (Option Color-Target))) (→ (List Field))
      (match target
        ((Some target) (Cons (flag #t) (target-fields target)))
        ((None) (list (flag #f)))))

    (define (target-fields (target Color-Target)) (→ (List Field))
      (Cons (Text (texture-format-name (● target format)))
            (match (● target blend)
              ((Some blend)
               (Cons (flag #t)
                     (append (component-fields (● blend color))
                             (component-fields (● blend alpha)))))
              ((None) (list (flag #f))))))

    (define (topology-name (topology Topology)) (→ String)
      (match topology
        ((Point-List) "point-list")
        ((Line-List) "line-list")
        ((Line-Strip) "line-strip")
        ((Triangle-List) "triangle-list")
        ((Triangle-Strip) "triangle-strip")))

    (define (cull-name (cull Cull-Mode)) (→ String)
      (match cull
        ((Cull-None) "none")
        ((Cull-Front) "front")
        ((Cull-Back) "back")))

    (define (compare-name (compare Compare-Function)) (→ String)
      (match compare
        ((Compare-Never) "never")
        ((Compare-Less) "less")
        ((Compare-Equal) "equal")
        ((Compare-Less-Equal) "less-equal")
        ((Compare-Greater) "greater")
        ((Compare-Not-Equal) "not-equal")
        ((Compare-Greater-Equal) "greater-equal")
        ((Compare-Always) "always")))

    ;; The module, the vertex entry and buffers, the fragment stage if any
    ;; (entry, targets), topology, cull mode, and the depth state if any
    ;; (format, whether it writes, compare). Its layout is "auto".

    (define (pipeline-fields (descriptor Render-Pipeline-Descriptor)) (→ (List Field))
      (concatenate
       (list (list (Text (● descriptor label))
                   (word (gpu-handle-id (● descriptor module)))
                   (Text (● descriptor vertex-entry)))
             (counted (● descriptor buffers) layout-fields)
             (match (● descriptor fragment)
               ((Some fragment)
                (Cons (flag #t)
                      (Cons (Text (● fragment entry))
                            (counted (● fragment targets) optional-target-fields))))
               ((None) (list (flag #f))))
             (list (Text (topology-name (● descriptor topology)))
                   (Text (cull-name (● descriptor cull))))
             (match (● descriptor depth)
               ((Some depth)
                (list (flag #t)
                      (Text (texture-format-name (● depth format)))
                      (flag (● depth write))
                      (Text (compare-name (● depth compare)))))
               ((None) (list (flag #f)))))))

    ;; The module and its entry point.

    (define (compute-pipeline-fields (descriptor Compute-Pipeline-Descriptor)) (→ (List Field))
      (list (Text (● descriptor label))
            (word (gpu-handle-id (● descriptor module)))
            (Text (● descriptor entry))))

    (define (query-set-fields (descriptor Query-Set-Descriptor)) (→ (List Field))
      (list (Text (● descriptor label)) (word (● descriptor count))))

    (define (view-dimension-name (dimension View-Dimension)) (→ String)
      (match dimension
        ((View-2d) "2d")
        ((View-2d-Array) "2d-array") ((View-Cube) "cube")))

    ;; Dimension, first level and count, first layer and count (0 for the
    ;; rest). A view has no label.

    (define (view-fields (descriptor Texture-View-Descriptor)) (→ (List Field))
      (list (Text (view-dimension-name (● descriptor dimension)))
            (word (● descriptor base-mip))
            (word (● descriptor mips))
            (word (● descriptor base-layer))
            (word (● descriptor layers))))

    ;; Binding, then 0 with buffer, offset and size (0 for the rest), 1 with
    ;; a view, or 2 with a sampler.

    (define (entry-fields (entry Bind-Group-Entry)) (→ (List Field))
      (match entry
        ((Buffer-Entry binding buffer offset size)
         (list (word binding) (word 0) (word (gpu-handle-id buffer)) (word offset) (word size)))
        ((Texture-Entry binding view) (list (word binding) (word 1) (word (gpu-handle-id view))))
        ((Sampler-Entry binding sampler)
         (list (word binding) (word 2) (word (gpu-handle-id sampler))))))

    ;; The pipeline whose layout it takes, the group's index, and its
    ;; entries.

    (define (bind-group-fields (descriptor Bind-Group-Descriptor)) (→ (List Field))
      (Cons (Text (● descriptor label))
            (Cons (word (match (● descriptor pipeline)
                          ((Render-Pipeline pipeline) (gpu-handle-id pipeline))
                          ((Compute-Pipeline pipeline) (gpu-handle-id pipeline))))
                  (Cons (word (● descriptor group))
                        (counted (● descriptor entries) entry-fields)))))

    ;; ---- On the host's device ----

    ;; `host-gpu` runs each operation on the device host/browser/gpu.mjs
    ;; holds, through (snail runtime gpu), and host/browser/gpu.mjs knows each
    ;; object by the id it gave it. The browser target provides it to a
    ;; page's main. A program on Node makes it itself, where it uses the
    ;; device, as a page makes its `Fetch`, so a Node program that draws
    ;; nothing links none of it. Node's device is Dawn's
    ;; (host/native/gpu.mjs); it has no screen, so there `current-texture`
    ;; fails, and it decodes images as a page does.
    ;;
    ;;   (let* ((gpu (host-gpu host)) (info (request-device gpu))) ...)

    (define (host-gpu (host Host)) (→ Gpu)
      (new Gpu
        (request-device requested)
        (storage-binding-size host-storage-binding-size)
        (create-buffer
         (lambda (descriptor) (unsafe-gpu-handle (made 0 (buffer-fields descriptor)))))
        (write-buffer
         (lambda (buffer offset bytes) (host-write-buffer (gpu-handle-id buffer) offset bytes)))
        (read-buffer (lambda (buffer offset size) (read-bytes (gpu-handle-id buffer) offset size)))
        (create-multisample-texture (lambda (samples desc)
                                      (unsafe-gpu-handle
                                       (made 8 (Cons (word samples) (texture-fields desc))))))
        (create-layout (lambda (label groups)
                         (unsafe-gpu-handle (made 9 (layout-binding-fields label groups)))))
        (create-raster-pipeline (lambda (layout samples desc)
                                  (unsafe-gpu-handle (made 10 (Cons (word (gpu-handle-id layout))
                                                                    (Cons (word samples)
                                                                          (pipeline-fields
                                                                           desc)))))))
        (create-texture
         (lambda (descriptor) (unsafe-gpu-handle (made 1 (texture-fields descriptor)))))
        (create-view
         (lambda (texture descriptor)
           (unsafe-gpu-handle
            (host-create-view (gpu-handle-id texture) (fields-bytes (view-fields descriptor))))))
        (write-texture
         (lambda (copy bytes-per-row width height bytes)
           (host-write-texture (gpu-handle-id (● copy texture))
                               (● copy mip)
                               (● copy x)
                               (● copy y)
                               (● copy layer)
                               bytes-per-row
                               width
                               height
                               bytes)))
        (decode-image decoded)
        (create-sampler
         (lambda (descriptor) (unsafe-gpu-handle (made 2 (sampler-fields descriptor)))))
        (create-shader-module
         (lambda (descriptor) (unsafe-gpu-handle (made 3 (module-fields descriptor)))))
        (create-render-pipeline
         (lambda (descriptor)
           (unsafe-gpu-handle (made 4 (pipeline-fields descriptor)))))
        (create-bind-group
         (lambda (descriptor) (unsafe-gpu-handle (made 5 (bind-group-fields descriptor)))))
        (create-command-encoder (lambda () (unsafe-gpu-handle (host-encoder))))
        (copy-buffer-to-buffer
         (lambda (encoder source source-offset destination destination-offset size)
           (host-copy-buffer (gpu-handle-id encoder)
                             (gpu-handle-id source)
                             source-offset
                             (gpu-handle-id destination)
                             destination-offset
                             size)))
        (copy-texture-to-buffer
         (lambda (encoder copy buffer offset bytes-per-row width height)
           (host-copy-texture-to-buffer (gpu-handle-id encoder)
                                        (gpu-handle-id (● copy texture))
                                        (● copy mip)
                                        (● copy x)
                                        (● copy y)
                                        (● copy layer)
                                        (gpu-handle-id buffer)
                                        offset
                                        bytes-per-row
                                        width
                                        height)))
        (copy-texture-to-texture
         (lambda (encoder source destination width height)
           (host-copy-texture (gpu-handle-id encoder)
                              (gpu-handle-id (● source texture))
                              (● source mip)
                              (● source x)
                              (● source y)
                              (● source layer)
                              (gpu-handle-id (● destination texture))
                              (● destination mip)
                              (● destination x)
                              (● destination y)
                              (● destination layer)
                              width
                              height)))
        (begin-render-pass
         (lambda (encoder descriptor)
           (attachments descriptor)
           (unsafe-gpu-handle (host-begin-pass (gpu-handle-id encoder)))))
        (set-pipeline
         (lambda (pass pipeline) (host-set-pipeline (gpu-handle-id pass) (gpu-handle-id pipeline))))
        (set-bind-group
         (lambda (pass index group)
           (host-set-bind-group (gpu-handle-id pass) index (gpu-handle-id group))))
        (set-vertex-buffer
         (lambda (pass slot buffer offset)
           (host-set-vertex-buffer (gpu-handle-id pass) slot (gpu-handle-id buffer) offset)))
        (set-index-buffer
         (lambda (pass buffer format offset)
           (host-set-index-buffer (gpu-handle-id pass)
                                  (gpu-handle-id buffer)
                                  (match format
                                    ((Uint16-Index) 0)
                                    ((Uint32-Index) 1))
                                  offset)))
        (set-scissor-rect
         (lambda (pass x y width height) (host-set-scissor (gpu-handle-id pass) x y width height)))
        (draw
         (lambda (pass vertices instances first-vertex first-instance)
           (host-draw (gpu-handle-id pass) vertices instances first-vertex first-instance)))
        (draw-indexed
         (lambda (pass indices instances first-index base-vertex first-instance)
           (host-draw-indexed (gpu-handle-id pass)
                              indices
                              instances
                              first-index
                              base-vertex
                              first-instance)))
        (draw-indexed-indirect
         (lambda (pass buffer offset)
           (host-draw-indexed-indirect (gpu-handle-id pass) (gpu-handle-id buffer) offset)))
        (end-pass (lambda (pass) (host-end-pass (gpu-handle-id pass))))
        (create-compute-pipeline
         (lambda (descriptor)
           (unsafe-gpu-handle (made 6 (compute-pipeline-fields descriptor)))))
        (begin-compute-pass
         (lambda (encoder) (unsafe-gpu-handle (host-begin-compute (gpu-handle-id encoder)))))
        (begin-timed-compute-pass
         (lambda (encoder writes)
           (timestamp-writes writes)
           (unsafe-gpu-handle (host-begin-compute (gpu-handle-id encoder)))))
        (begin-timed-render-pass
         (lambda (encoder descriptor writes)
           (attachments descriptor)
           (timestamp-writes writes)
           (unsafe-gpu-handle (host-begin-pass (gpu-handle-id encoder)))))
        (create-query-set
         (lambda (descriptor) (unsafe-gpu-handle (made 7 (query-set-fields descriptor)))))
        (resolve-query-set
         (lambda (encoder query-set first count buffer offset)
           (host-resolve-queries (gpu-handle-id encoder)
                                 (gpu-handle-id query-set)
                                 first
                                 count
                                 (gpu-handle-id buffer)
                                 offset)))
        (set-compute-pipeline
         (lambda (pass pipeline)
           (host-set-compute-pipeline (gpu-handle-id pass) (gpu-handle-id pipeline))))
        (set-compute-bind-group
         (lambda (pass index group)
           (host-set-compute-bind-group (gpu-handle-id pass) index (gpu-handle-id group))))
        (dispatch-workgroups (lambda (pass x y z) (host-dispatch (gpu-handle-id pass) x y z)))
        (dispatch-workgroups-indirect
         (lambda (pass buffer offset)
           (host-dispatch-indirect (gpu-handle-id pass) (gpu-handle-id buffer) offset)))
        (end-compute-pass (lambda (pass) (host-end-compute (gpu-handle-id pass))))
        (finish
         (lambda (encoder) (unsafe-gpu-handle (host-finish (gpu-handle-id encoder)))))
        (submit submitted)
        (work-done (lambda () (through-host host-start-done host-finish-done) (unit)))
        (current-texture
         (lambda ()
           (let ((id (host-current-texture)))
             (new Image
               (texture (unsafe-gpu-handle id))
               (width (host-current-width))
               (height (host-current-height))))))
        (destroy (lambda (object) (host-destroy (object-id object))))))

    ;; ---- The host's objects ----

    ;; An object of the host's kind `kind`, in the order of `made` in
    ;; host/browser/gpu.mjs, from its descriptor's fields.

    (define (made (kind I32) (fields (List Field))) (→ I32)
      (host-create kind (fields-bytes fields)))

    (define (object-id (object Gpu-Object)) (→ I32)
      (match object
        ((Pipeline-Layout-Object layout) (gpu-handle-id layout))
        ((Buffer-Object buffer) (gpu-handle-id buffer))
        ((Texture-Object texture) (gpu-handle-id texture))
        ((View-Object view) (gpu-handle-id view))
        ((Sampler-Object sampler) (gpu-handle-id sampler))
        ((Module-Object module) (gpu-handle-id module))
        ((Pipeline-Object pipeline) (gpu-handle-id pipeline))
        ((Compute-Pipeline-Object pipeline) (gpu-handle-id pipeline))
        ((Bind-Group-Object group) (gpu-handle-id group))
        ((Query-Set-Object query-set) (gpu-handle-id query-set))))

    ;; Each command buffer is queued, then the queue submitted.

    (define (submitted (buffers (List Gpu-Command-Buffer))) (→ Unit)
      (for-each (lambda (buffer) (host-queue-buffer (gpu-handle-id buffer))) buffers)
      (host-submit))

    ;; ---- The host's passes ----

    ;; Each attachment is its view, its load and its store, in one call.

    (define (attachments (descriptor Render-Pass-Descriptor)) (→ Unit)
      (for-each (lambda (attachment)
                  (match attachment
                    ((Some attachment) (color-attachment attachment))
                    ((None) (host-pass-no-color))))
                (● descriptor colors))
      (match (● descriptor depth)
        ((Some attachment) (depth-attachment attachment))
        ((None) (unit))))

    (define (color-attachment (attachment Color-Attachment)) (→ Unit)
      (let ((view (gpu-handle-id (● attachment view))) (store (store-flag (● attachment store)))
            (resolve (match (● attachment resolve) ((Some v) (gpu-handle-id v)) ((None) 0))))
        (match (● attachment load)
          ((Clear color)
           (host-pass-color view
                            1
                            (● color red)
                            (● color green)
                            (● color blue)
                            (● color alpha)
                            store resolve))
          ((Keep) (host-pass-color view 0 0.0 0.0 0.0 0.0 store resolve)))))

    (define (depth-attachment (attachment Depth-Attachment)) (→ Unit)
      (let ((view (gpu-handle-id (● attachment view))) (store (store-flag (● attachment store))))
        (match (● attachment load)
          ((Clear-Depth depth) (host-pass-depth view 1 depth store))
          ((Keep-Depth) (host-pass-depth view 0 0.0 store))
          ((Read-Only-Depth) (host-pass-depth view 2 0.0 store)))))

    (define (store-flag (store Bool)) (→ I32) (if store 1 0))

    ;; A pass's timestamp writes, in one call before it begins.
    (define (timestamp-writes (writes Timestamp-Writes)) (→ Unit)
      (host-pass-timestamps (gpu-handle-id (● writes query-set))
                            (● writes beginning)
                            (● writes end)))

    ;; ---- Requesting the device ----

    ;; The host asks its adapter for the baseline features, and for the
    ;; optional ones it has (host/browser/gpu.mjs); it has told why it has
    ;; no device.

    (define (requested) (→ Device-Info)
      (let ((status (through-host host-start-device host-finish-device)))
        (unless (= status 0)
          (panic "gpu: this host has no WebGPU device with the baseline features"))
        (new Device-Info
          (format (texture-format-named (reply (host-device-format))))
          (features (words (reply (host-device-features))))
          (storage-binding-size (host-storage-binding-size)))))

    (define (reply (count I32)) (→ String)
      (string-generate (i32->i64 count)
                       (lambda (index)
                         (integer->char (i32->i64 (host-reply-scalar (i64->i32 index)))))))

    ;; The words of a text separated by single spaces.

    (define (words (text String)) (→ (List String))
      (if (= text "")
          (Nil)
          (match (string-index text #\space)
            ((Some at)
             (Cons (substring text 0 at) (words (substring text (+ at 1) (string-length text)))))
            ((None) (list text)))))

    ;; ---- Waiting on the host ----

    (define (read-bytes (buffer I32) (offset I32) (size I32)) (→ Bytes)
      (let ((count (through-host (lambda (ticket) (host-start-read ticket buffer offset size))
                                 host-finish-read)))
        (array-generate (i32->i64 count) (lambda (index) (host-read-byte (i64->i32 index))))))

    ;; The host decodes the image and holds its texture until it is kept.

    ;; The host answers a width of 0 for bytes it does not decode.
    (define (decoded (bytes Bytes)) (→ (Option Image))
      (let ((width (through-host (lambda (ticket)
                                   (host-start-decode ticket
                                                      (texture-usage-bits (list (Texture-Binding)
                                                                                (Texture-Copy-Src)
                                                                                (Texture-Copy-Dst)
                                                                                (Render-Attachment)))
                                                      bytes))
                                 host-finish-decode)))
        (if (= width 0)
            (None)
            (let ((height (host-decoded-height)))
              (Some (new Image
                      (texture (unsafe-gpu-handle (host-keep-decoded)))
                      (width width)
                      (height height)))))))

    ;; ---- A recording Gpu ----

    ;; A `Gpu` that runs nothing: it numbers the objects a program
    ;; makes and records a line for each operation the page would send to the
    ;; host, so a graphics library's test reads what it asked of WebGPU. A
    ;; buffer reads as zeros, an image is as large as its PNG header says, and
    ;; the canvas is 640 by 480.

    ;; ---- Recording ----

    (record Recording
      ((next I32)
       (lines (List String))))

    (define (note! (recording Recording) (words (List String))) (→ Unit)
      (set! (● recording lines) (Cons (string-join words " ") (● recording lines))))

    ;; The work's answer and the lines it recorded, in order.

    (define (with-recorded-gpu (work (Fn Gpu → T)))
      (→ (Pair T (List String)))
      (∀ (T))
      (let ((recording (new Recording (next 1) (lines (Nil)))))
        (let ((value (work (new Gpu
                             (request-device
                              (lambda ()
                                (note! recording (list "request-device"))
                                (new Device-Info
                                  (format (Bgra8-Unorm))
                                  (features (Nil))
                                  (storage-binding-size 134217728))))
                             (storage-binding-size (lambda () 134217728))
                             (create-buffer
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "buffer" (buffer-fields descriptor)))))
                             (write-buffer
                              (lambda (buffer offset bytes)
                                (note! recording
                                       (list "write-buffer"
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)
                                             (repr (array-length bytes))))))
                             (read-buffer
                              (lambda (buffer offset size)
                                (note! recording
                                       (list "read-buffer"
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)
                                             (repr size)))
                                (make-array (i32->i64 size) (i32->u8 0))))
                             (create-multisample-texture (lambda (samples desc)
                                                           (unsafe-gpu-handle (made! recording
                                                                                     "texture"
                                                                                     (Cons
                                                                                      (Word samples)
                                                                                      (texture-fields
                                                                                       desc))))))
                             (create-layout (lambda (label groups)
                                              (unsafe-gpu-handle (made! recording
                                                                        "pipeline-layout"
                                                                        (layout-binding-fields label
                                                                                               groups)))))
                             (create-raster-pipeline (lambda (layout samples desc)
                                                       (unsafe-gpu-handle
                                                        (made! recording "render-pipeline"
                                                               (Cons (Word (gpu-handle-id layout))
                                                                     (Cons (Word samples)
                                                                           (pipeline-fields
                                                                            desc)))))))
                             (create-texture
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "texture" (texture-fields descriptor)))))
                             (create-view
                              (lambda (texture descriptor)
                                (unsafe-gpu-handle (made! recording
                                                          "view"
                                                          (Cons
                                                           (Text (repr (gpu-handle-id texture)))
                                                           (view-fields descriptor))))))
                             (write-texture
                              (lambda (copy bytes-per-row width height bytes)
                                (note! recording
                                       (list "write-texture"
                                             (repr (gpu-handle-id (● copy texture)))
                                             (copy-text copy)
                                             (repr bytes-per-row)
                                             (repr width)
                                             (repr height)
                                             (repr (array-length bytes))))))
                             (decode-image (lambda (bytes) (decoded! recording bytes)))
                             (create-sampler
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "sampler" (sampler-fields descriptor)))))
                             (create-shader-module
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "shader" (module-fields descriptor)))))
                             (create-render-pipeline
                              (lambda (descriptor)
                                (unsafe-gpu-handle (made! recording
                                                          "render-pipeline"
                                                          (pipeline-fields descriptor)))))
                             (create-bind-group
                              (lambda (descriptor)
                                (unsafe-gpu-handle (made!
                                                    recording
                                                    "bind-group"
                                                    (bind-group-fields descriptor)))))
                             (create-command-encoder
                              (lambda ()
                                (unsafe-gpu-handle (transient! recording "encoder" (Nil)))))
                             (copy-buffer-to-buffer
                              (lambda (encoder source
                                               source-offset
                                               destination
                                               destination-offset
                                               size)
                                (note! recording
                                       (list "copy-buffer-to-buffer"
                                             (repr (gpu-handle-id encoder))
                                             (repr (gpu-handle-id source))
                                             (repr source-offset)
                                             (repr (gpu-handle-id destination))
                                             (repr destination-offset)
                                             (repr size)))))
                             (copy-texture-to-buffer
                              (lambda (encoder copy buffer offset bytes-per-row width height)
                                (note! recording
                                       (list "copy-texture-to-buffer"
                                             (repr (gpu-handle-id encoder))
                                             (repr (gpu-handle-id (● copy texture)))
                                             (copy-text copy)
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)
                                             (repr bytes-per-row)
                                             (repr width)
                                             (repr height)))))
                             (copy-texture-to-texture
                              (lambda (encoder source destination width height)
                                (note! recording
                                       (list "copy-texture-to-texture"
                                             (repr (gpu-handle-id encoder))
                                             (repr (gpu-handle-id (● source texture)))
                                             (copy-text source)
                                             (repr (gpu-handle-id (● destination texture)))
                                             (copy-text destination)
                                             (repr width)
                                             (repr height)))))
                             (begin-render-pass
                              (lambda (encoder descriptor)
                                (let* ((encoder (repr (gpu-handle-id encoder)))
                                       (attachments (pass-words descriptor)))
                                  (unsafe-gpu-handle (transient!
                                                      recording
                                                      "pass"
                                                      (Cons encoder attachments))))))
                             (set-pipeline
                              (lambda (pass pipeline)
                                (note! recording
                                       (list "set-pipeline"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id pipeline))))))
                             (set-bind-group
                              (lambda (pass index group)
                                (note! recording
                                       (list "set-bind-group"
                                             (repr (gpu-handle-id pass))
                                             (repr index)
                                             (repr (gpu-handle-id group))))))
                             (set-vertex-buffer
                              (lambda (pass slot buffer offset)
                                (note! recording
                                       (list "set-vertex-buffer"
                                             (repr (gpu-handle-id pass))
                                             (repr slot)
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)))))
                             (set-index-buffer
                              (lambda (pass buffer format offset)
                                (note! recording
                                       (list "set-index-buffer"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id buffer))
                                             (match format
                                               ((Uint16-Index) "uint16")
                                               ((Uint32-Index) "uint32"))
                                             (repr offset)))))
                             (set-scissor-rect
                              (lambda (pass x y width height)
                                (note! recording
                                       (list "set-scissor-rect"
                                             (repr (gpu-handle-id pass))
                                             (repr x)
                                             (repr y)
                                             (repr width)
                                             (repr height)))))
                             (draw
                              (lambda (pass vertices instances first-vertex first-instance)
                                (note! recording
                                       (list "draw"
                                             (repr (gpu-handle-id pass))
                                             (repr vertices)
                                             (repr instances)
                                             (repr first-vertex)
                                             (repr first-instance)))))
                             (draw-indexed
                              (lambda (pass indices
                                            instances
                                            first-index
                                            base-vertex
                                            first-instance)
                                (note! recording
                                       (list "draw-indexed"
                                             (repr (gpu-handle-id pass))
                                             (repr indices)
                                             (repr instances)
                                             (repr first-index)
                                             (repr base-vertex)
                                             (repr first-instance)))))
                             (draw-indexed-indirect
                              (lambda (pass buffer offset)
                                (note! recording
                                       (list "draw-indexed-indirect"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)))))
                             (end-pass
                              (lambda (pass)
                                (note! recording (list "end-pass" (repr (gpu-handle-id pass))))))
                             (create-compute-pipeline
                              (lambda (descriptor)
                                (unsafe-gpu-handle (made! recording
                                                          "compute-pipeline"
                                                          (compute-pipeline-fields descriptor)))))
                             (begin-compute-pass
                              (lambda (encoder)
                                (unsafe-gpu-handle (transient! recording
                                                               "compute-pass"
                                                               (list
                                                                (repr (gpu-handle-id encoder)))))))
                             (begin-timed-compute-pass
                              (lambda (encoder writes)
                                (unsafe-gpu-handle (transient! recording
                                                               "compute-pass"
                                                               (Cons (repr (gpu-handle-id encoder))
                                                                     (timestamp-words writes))))))
                             (begin-timed-render-pass
                              (lambda (encoder descriptor writes)
                                (let* ((encoder (repr (gpu-handle-id encoder)))
                                       (attachments (pass-words descriptor)))
                                  (unsafe-gpu-handle (transient! recording
                                                                 "pass"
                                                                 (Cons encoder
                                                                       (append attachments
                                                                               (timestamp-words
                                                                                writes))))))))
                             (create-query-set
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "query-set" (query-set-fields descriptor)))))
                             (resolve-query-set
                              (lambda (encoder query-set first count buffer offset)
                                (note! recording
                                       (list "resolve-query-set"
                                             (repr (gpu-handle-id encoder))
                                             (repr (gpu-handle-id query-set))
                                             (repr first)
                                             (repr count)
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)))))
                             (set-compute-pipeline
                              (lambda (pass pipeline)
                                (note! recording
                                       (list "set-compute-pipeline"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id pipeline))))))
                             (set-compute-bind-group
                              (lambda (pass index group)
                                (note! recording
                                       (list "set-compute-bind-group"
                                             (repr (gpu-handle-id pass))
                                             (repr index)
                                             (repr (gpu-handle-id group))))))
                             (dispatch-workgroups
                              (lambda (pass x y z)
                                (note! recording
                                       (list "dispatch-workgroups"
                                             (repr (gpu-handle-id pass))
                                             (repr x)
                                             (repr y)
                                             (repr z)))))
                             (dispatch-workgroups-indirect
                              (lambda (pass buffer offset)
                                (note! recording
                                       (list "dispatch-workgroups-indirect"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)))))
                             (end-compute-pass
                              (lambda (pass)
                                (note! recording
                                       (list "end-compute-pass" (repr (gpu-handle-id pass))))))
                             (finish
                              (lambda (encoder)
                                (let ((encoder (repr (gpu-handle-id encoder))))
                                  (unsafe-gpu-handle
                                   (transient! recording "command-buffer" (list encoder))))))
                             (submit (lambda (buffers) (submitted! recording buffers)))
                             (work-done (lambda () (note! recording (list "work-done"))))
                             (current-texture
                              (lambda ()
                                (new Image
                                  (texture
                                   (unsafe-gpu-handle (transient! recording "canvas" (Nil))))
                                  (width 640)
                                  (height 480))))
                             (destroy
                              (lambda (object)
                                (note!
                                 recording
                                 (list "destroy" (repr (object-id object))))))))))
          (Pair value (reverse (● recording lines))))))

    ;; ---- Objects ----

    ;; Objects are numbered from 1 in the order they are made.

    (define (numbered! (recording Recording)) (→ I32)
      (let ((id (● recording next)))
        (set! (● recording next) (+ id 1))
        id))

    (define (made! (recording Recording) (kind String) (fields (List Field))) (→ I32)
      (let ((id (numbered! recording)))
        (note! recording (list "create" kind (repr id) (fields-text fields)))
        id))

    ;; A frame's object, recorded with what it was made from.

    (define (transient! (recording Recording) (kind String) (words (List String))) (→ I32)
      (let ((id (numbered! recording)))
        (note! recording (append (list kind (repr id)) words))
        id))

    ;; A pass's timestamp writes as the page's call sends them.
    (define (timestamp-words (writes Timestamp-Writes)) (→ (List String))
      (list "timestamps"
            (repr (gpu-handle-id (● writes query-set)))
            (repr (● writes beginning))
            (repr (● writes end))))

    ;; A pass's attachments as the page's calls send them: each view, its
    ;; load and its store.

    (define (pass-words (descriptor Render-Pass-Descriptor)) (→ (List String))
      (append (concatenate
               (map (lambda (optional)
                      (match optional
                        ((Some attachment) (attachment-words attachment))
                        ((None) (list "none"))))
                    (● descriptor colors)))
              (match (● descriptor depth)
                ((Some attachment)
                 (concatenate
                  (list (list "depth" (repr (gpu-handle-id (● attachment view))))
                        (match (● attachment load)
                          ((Clear-Depth depth) (list "clear" (repr depth)))
                          ((Keep-Depth) (list "load"))
                          ((Read-Only-Depth) (list "read-only")))
                        (list (if (● attachment store) "store" "discard")))))
                ((None) (Nil)))))

    (define (attachment-words (attachment Color-Attachment)) (→ (List String))
      (concatenate (list (list (repr (gpu-handle-id (● attachment view))))
                         (match (● attachment load)
                           ((Clear color)
                            (list "clear"
                                  (repr (● color red))
                                  (repr (● color green))
                                  (repr (● color blue))
                                  (repr (● color alpha))))
                           ((Keep) (list "load")))
                         (list (if (● attachment store) "store" "discard")))))

    (define (copy-text (copy Texture-Copy)) (→ String)
      (string-append "mip "
                     (repr (● copy mip))
                     " at "
                     (repr (● copy x))
                     ","
                     (repr (● copy y))
                     " layer "
                     (repr (● copy layer))))

    (define (submitted! (recording Recording) (buffers (List Gpu-Command-Buffer))) (→ Unit)
      (note! recording
             (Cons "submit" (map (lambda (buffer) (repr (gpu-handle-id buffer))) buffers))))

    ;; ---- Images ----

    ;; A PNG's size is in its header, big-endian after the signature and
    ;; the header's length and type; anything else is one texel.

    (define (decoded! (recording Recording) (bytes Bytes)) (→ (Option Image))
      (let* ((png? (and (>= (array-length bytes) 24) (= (array-ref bytes 1) 80)))
             (width (if png? (big-endian bytes 16) 1))
             (height (if png? (big-endian bytes 20) 1)))
        (Some (new Image
                (texture
                 (unsafe-gpu-handle
                  (transient! recording "decode-image" (list (repr width) (repr height)))))
                (width width)
                (height height)))))

    (define (big-endian (bytes Bytes) (at I64)) (→ I32)
      (fold-left (lambda (value index)
                   (i32-or (i32-shift-left value 8) (u8->i32 (array-ref bytes (+ at index)))))
                 0
                 (iota 4)))

    ))
