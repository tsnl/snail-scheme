;; The renderer keeps what frames draw — meshes and the palettes their
;; materials come from, sets of lights, environments and ground fields —
;; each named by an ID it gives, and draws one `Scene` a frame
;; ((snail shell graphics scene)), keeping nothing of the scene itself.
;; A trace is an observer of the same operations: each resource as it was
;; made and each frame's scene, which a renderer on another device replays.
(define-library (snail shell graphics renderer)
  (export Renderer
          RendererConfig
          make-renderer
          release-renderer!
          create-mesh!
          create-scene-node!
          delete-mesh!
          set-mesh-frames!
          mesh-bounds
          mesh-counts
          create-fixtures!
          create-moving-lights!
          delete-lights!
          create-environment!
          delete-environment!
          create-field!
          field-plane
          capture-field-tiles!
          render!
          present-render!
          renderer-output
          renderer-size
          renderer-forward)
  (import
   (snail core base)
   (snail core io)
   (snail core table)
   (snail shell json)
   (snail shell wire)
   (snail shell gpu)
   (snail shell graphics api-trace)
   (snail shell graphics renderer model)
   (snail shell graphics gltf)
   (snail shell graphics pod)
   (only (snail shell graphics animation) product-column v4)
   (only (snail shell game rigid-body) V3 v3)
   (only (snail shell graphics raster) Plane make-plane release-plane)
   (only (snail shell graphics passes) Tone Neutral Photographic Filmic)
   (snail shell graphics forward scene)
   (snail shell graphics forward lights)
   (snail shell graphics forward environment)
   (snail shell graphics forward render)
   (snail shell graphics compositor)
   (snail shell graphics scene))
  (begin

    ;; ---- Resources ----

    ;; A palette's materials bound once, and how many meshes draw with it.
    (record PaletteResource
      ((palette Palette)
       (bound (Array BoundMaterial))
       (users I64)))
    ;; A mesh's geometry, the palette it draws with, and its skin's first
    ;; influence in the shared buffer, or -1.
    (record MeshResource
      ((model Model)
       (palette I64)
       (influence I64)))
    ;; Fixtures are binned into the light grid once for as long as a frame
    ;; places the same ones; moving lights, such as a car's lamps, which
    ;; one transform places together, are written every frame.
    (enum LightsResource
      (Fixtures ((lights (List Punctual))))
      (Moving ((lights (List Punctual)))))
    (record Grid
      ((key Bytes)
       (grid LightGrid)
       (capacity I64)))
    (record RenderResources
      ((meshes (Table MeshResource))
       (palettes (Table PaletteResource))
       (lights (Table LightsResource))
       (environments (Table Environment))
       (fields (Table Ground))
       (unpacker Unpacker)
       (next I64)))
    ;; The device and what every frame shares: the forward context, its tone
    ;; curve, the light grid, the ground field of a frame that names none,
    ;; the compositor, and the last frame's image and size.
    (record RenderContext
      ((gpu Gpu)
       (surface-format TextureFormat)
       (forward Forward)
       (tone Tone)
       (grid (Option Grid))
       (bare Ground)
       (compositor (Option Compositor))
       (image (Option Plane))
       (width I32)
       (height I32)))
    (record Renderer
      ((config RendererConfig)
       (context RenderContext)
       (resources RenderResources)
       (replay (Fn InputPort (Option I64) → I64))))

    (define (make-ground (gpu Gpu) (w I32) (h I32) (frame Vec4f)) (→ Ground)
      (let ((plane (make-plane gpu "scene/ground-field" w h (Rgba8Unorm)
                               (list (TextureBinding)
                                     (StorageBinding)
                                     (TextureCopySrc)
                                     (TextureCopyDst))))
            (b ((● gpu create-buffer) (new BufferDescriptor (label "scene/ground-frame") (size 16)
                                           (usage (list (Uniform) (CopyDst)))))))
        ((● gpu write-buffer) b 0 (pod-bytes (ann (shape) (Shape Vec4f)) frame))
        (new Ground (plane plane) (frame b))))
    (define (release-ground (gpu Gpu) (g Ground)) (→ Unit)
      (release-plane gpu (● g plane))
      ((● gpu destroy) (BufferObject (● g frame))))

    (define (make-renderer (gpu Gpu) (config RendererConfig)) (→ Renderer)
      (let ((c (new RenderContext
                 (gpu gpu)
                 (surface-format (● ((● gpu request-device)) format))
                 (forward (make-forward gpu 1 1 1 (Photographic)))
                 (tone (Photographic))
                 (grid (None))
                 (bare (make-ground gpu 1 1 (v4 0.0 0.0 0.0 0.0)))
                 (compositor (None))
                 (image (None)) (width 0) (height 0)))
            (res (new RenderResources
                   (meshes (empty-table))
                   (palettes (empty-table))
                   (lights (empty-table))
                   (environments (empty-table))
                   (fields (empty-table))
                   (unpacker (make-unpacker gpu))
                   (next 1))))
        (new Renderer (config config) (context c) (resources res)
             (replay (lambda (port limit)
                       (replay-commands! port limit
                                         (lambda (cmd)
                                           (apply-command! c res cmd)
                                           (match (● config trace)
                                             ((Some out)
                                              (write-command! out
                                                              (● cmd op)
                                                              (● cmd args)
                                                              (● cmd blocks)))
                                             (_ (unit))))))))))

    (define (found (table (Table T)) (id I64) (what String)) (→ T) (∀ (T))
      (match (table-ref table (show id))
        ((Some x) x)
        ((None) (panic (string-append "unknown renderer " what)))))
    ;; An ID a replayed command names: one the renderer has not given yet.
    (define (new-id (res RenderResources) (id I64)) (→ I64)
      (when (or (< id (● res next)) (>= id 9223372036854775807))
        (panic "invalid renderer resource id"))
      (set! (● res next) (+ id 1))
      id)
    (define (fresh-id (res RenderResources)) (→ I64)
      (new-id res (● res next)))
    (define (traced (config RendererConfig) (op String) (args Json) (blocks (List Bytes))) (→ Unit)
      (match (● config trace) ((Some out) (write-command! out op args blocks)) (_ (unit))))
    (define (id-args (id I64)) (→ Json)
      (trace-object (list (trace-field "id" (JsonInteger id)))))

    ;; Vectors stay readable in a trace's arguments.
    (define (number-value (j Json)) (→ F64)
      (match j
        ((JsonNumber n) n)
        ((JsonInteger n) (i64->f64 n))
        (_ (panic "expected a numeric renderer field"))))
    (define (numbers (j Json) (n I64)) (→ (List F64))
      (let ((a (trace-array j)))
        (unless (= (length a) n) (panic "invalid renderer vector length"))
        (map number-value a)))
    (define (v3-json (v V3)) (→ Json) (JsonArray (map JsonNumber (list (● v x) (● v y) (● v z)))))
    (define (json-v3 (j Json)) (→ V3)
      (let ((a (numbers j 3))) (v3 (list-ref a 0) (list-ref a 1) (list-ref a 2))))
    (define (v4-json (v Vec4f)) (→ Json)
      (JsonArray
       (map (lambda (x) (JsonNumber (f32->f64 x))) (list (● v x) (● v y) (● v z) (● v w)))))
    (define (json-v4 (j Json)) (→ Vec4f)
      (let ((a (map f64->f32 (numbers j 4))))
        (v4 (list-ref a 0) (list-ref a 1) (list-ref a 2) (list-ref a 3))))

    ;; ---- Frames and influences ----

    ;; Every palette's frames end to end, each material's after the one
    ;; before; each material's first frame is its base.
    (define (relayout-frames! (c RenderContext) (res RenderResources)) (→ Unit)
      (let loop ((left (table-values (● res palettes))) (at 0) (all (Nil)))
        (match left
          ((Nil)
           (write-frames! (● c gpu) (● c forward) (pack frame-shape (concatenate (reverse all)))))
          ((Cons p rest)
           (let* (
                  (tables (● p palette frames))
                  (bases (reverse (● (fold-left (lambda (acc frames)
                                                  (new Pair
                                                    (first (+ (● acc first) (length frames)))
                                                    (second (Cons (● acc first) (● acc second)))))
                                                (new Pair (first at) (second (Nil)))
                                                tables)
                                     second))))
             (rebase-palette! (● c gpu) (● p bound) (● p palette) bases)
             (loop rest (+ at (length (concatenate tables))) (Cons (concatenate tables) all)))))))

    ;; Every skin's influences end to end; a skinned mesh's first is where
    ;; its own begin.
    (define (relayout-influences! (c RenderContext) (res RenderResources)) (→ Unit)
      (let loop ((left (table-values (● res meshes))) (at 0) (all (Nil)))
        (match left
          ((Nil) (write-influences! (● c gpu) (● c forward) (array-concatenate (reverse all))))
          ((Cons m rest)
           (let ()
             (match (● m model skin)
               ((Some skin)
                (set! (● m influence) at)
                (loop rest (+ at (● skin vertices)) (Cons (● skin bytes) all)))
               ((None) (loop rest at all))))))))

    ;; ---- Meshes ----

    ;; A mesh of a glTF, with the palette of its own materials and images, or
    ;; that of `shares`, as a city's sectors draw with the city's, and its
    ;; skin, whose joints follow each instance's root.
    (define (create-mesh! (r Renderer)
                          (g Gltf)
                          (read (Fn (List String) → (List Bytes)))
                          (shares (Option MeshId))
                          (skin (Option SkinLayout)))
      (→ MeshId)
      (let* ((files
              (match shares ((Some _) (model-buffer-files g read)) ((None) (model-files g read))))
             (source (new MeshSource (gltf g) (buffers (model-buffers g files)) (skin skin)))
             (id (fresh-id (● r resources))))
        (add-mesh! (● r context) (● r resources) id shares source files)
        (traced (● r config) "createMesh" (● (mesh-command id (shared-id shares) source files) args)
                (● (mesh-command id (shared-id shares) source files) blocks))
        (new MeshId (id id))))
    ;; One mesh of every model a scene graph places, each placement baked in.
    (define (create-scene-node! (r Renderer)
                                (read (Fn (List String) → (List Bytes)))
                                (node SceneNode))
      (→ MeshId)
      (create-mesh! r (drawable (scene-geometry node (lambda (path) (read-model-file read path))))
                    read (None) (None)))
    (define (shared-id (shares (Option MeshId))) (→ I64)
      (match shares ((Some m) (● m id)) ((None) -1)))
    (define (add-mesh! (c RenderContext)
                       (res RenderResources)
                       (id I64)
                       (shares (Option MeshId))
                       (source MeshSource)
                       (files (List (Pair String Bytes))))
      (→ Unit)
      (let* ((gpu (● c gpu))
             (g (● source gltf))
             (palette-id (match shares
                           ((Some m) (let ((p (found (● res palettes)
                                                     (● (found (● res meshes) (● m id) "mesh")
                                                        palette)
                                                     "palette")))
                                       (set! (● p users) (+ (● p users) 1))
                                       (● (found (● res meshes) (● m id) "mesh") palette)))
                           ((None) (let ((palette (palette-of gpu g files (● source buffers))))
                                     (set! (● res palettes)
                                           (table-set (● res palettes) (show id)
                                                      (new PaletteResource
                                                        (palette palette)
                                                        (bound
                                                         (bind-palette gpu (● c forward) palette
                                                                       (map (lambda (m) 0)
                                                                            (● palette materials))))
                                                        (users 1))))
                                     id))))
             (palette (● (found (● res palettes) palette-id "palette") palette))
             (model
              (upload-model gpu (● res unpacker) g (● source buffers) palette (● source skin))))
        (when (null? (● g placed)) (panic "a mesh has no triangles"))
        (set! (● res meshes) (table-set (● res meshes) (show id)
                                        (new MeshResource
                                          (model model)
                                          (palette palette-id)
                                          (influence -1))))
        ;; A shared palette's frames are where they were.
        (match shares ((None) (relayout-frames! c res)) ((Some _) (unit)))
        (match (● source skin) ((Some _) (relayout-influences! c res)) ((None) (unit)))))

    (define (remove-mesh! (c RenderContext) (res RenderResources) (id I64)) (→ Unit)
      (let* ((m (found (● res meshes) id "mesh"))
             (p (found (● res palettes) (● m palette) "palette")))
        (release-model (● c gpu) (● m model))
        (set! (● res meshes) (table-remove (● res meshes) (show id)))
        (set! (● p users) (- (● p users) 1))
        (when (= (● p users) 0)
          (release-materials (● c gpu) (● p bound))
          (release-palette (● c gpu) (● p palette))
          (set! (● res palettes) (table-remove (● res palettes) (show (● m palette))))
          (relayout-frames! c res))
        (match (● m model skin) ((Some _) (relayout-influences! c res)) ((None) (unit)))))
    (define (delete-mesh! (r Renderer) (mesh MeshId)) (→ Unit)
      (remove-mesh! (● r context) (● r resources) (● mesh id))
      (traced (● r config) "deleteMesh" (id-args (● mesh id)) (Nil)))

    ;; Each of the mesh's palette's materials' frames, which its instances'
    ;; frame IDs choose among; every material keeps frame 0.
    (define (reframe! (c RenderContext)
                      (res RenderResources)
                      (id I64)
                      (frames (List (List MaterialFrame))))
      (→ Unit)
      (let ((p (found (● res palettes) (● (found (● res meshes) id "mesh") palette) "palette")))
        (unless (and (= (length frames) (length (● p palette materials)))
                     (every? (lambda (table) (not (null? table))) frames))
          (panic "a palette needs at least one frame for each material"))
        (set! (● p palette frames) frames)
        (relayout-frames! c res)))
    (define (set-mesh-frames! (r Renderer) (mesh MeshId) (frames (List (List MaterialFrame))))
      (→ Unit)
      (reframe! (● r context) (● r resources) (● mesh id) frames)
      (traced (● r config) "setFrames" (id-args (● mesh id)) (list (serialize frames))))

    (define (mesh-bounds (r Renderer) (mesh MeshId)) (→ (Pair (List F64) (List F64)))
      (let ((m (found (● r resources meshes) (● mesh id) "mesh")))
        (new Pair (first (● m model low)) (second (● m model high)))))
    ;; A mesh's vertices and triangles.
    (define (mesh-counts (r Renderer) (mesh MeshId)) (→ (Pair I64 I64))
      (let ((m (found (● r resources meshes) (● mesh id) "mesh")))
        (new Pair (first (● m model vertex-count))
             (second
              (quotient (fold-left (lambda (n d) (+ n (i32->i64 (● d count)))) 0 (● m model draws))
                        3)))))

    ;; ---- Lights, environments and ground fields ----

    (define (add-lights! (res RenderResources) (id I64) (lights LightsResource)) (→ LightsId)
      (set! (● res lights) (table-set (● res lights) (show id) lights))
      (new LightsId (id id)))
    (define (create-fixtures! (r Renderer) (lights (List Punctual))) (→ LightsId)
      (let ((id (fresh-id (● r resources))))
        (traced (● r config) "createFixtures" (id-args id) (list (serialize lights)))
        (add-lights! (● r resources) id (Fixtures lights))))
    (define (create-moving-lights! (r Renderer) (lights (List Punctual))) (→ LightsId)
      (let ((id (fresh-id (● r resources))))
        (traced (● r config) "createMovingLights" (id-args id) (list (serialize lights)))
        (add-lights! (● r resources) id (Moving lights))))
    (define (delete-lights! (r Renderer) (lights LightsId)) (→ Unit)
      (set! (● r resources lights) (table-remove (● r resources lights) (show (● lights id))))
      (traced (● r config) "deleteLights" (id-args (● lights id)) (Nil)))

    (define (tone-name (t Tone)) (→ String)
      (match t ((Filmic) "filmic") ((Neutral) "neutral") (_ "photographic")))
    ;; An environment as made, its baked bytes kept for a trace.
    (define (create-environment! (r Renderer) (env Environment)) (→ EnvironmentId)
      (let ((id (fresh-id (● r resources))))
        (set! (● r resources environments) (table-set (● r resources environments) (show id) env))
        (traced (● r config) "createEnvironment"
                (trace-object (list (trace-field "id" (JsonInteger id))
                                    (trace-field "sun" (v3-json (● env sun)))
                                    (trace-field "color" (v3-json (● env color)))
                                    (trace-field "disc" (JsonNumber (● env disc)))))
                (list (● env baked)))
        (new EnvironmentId (id id))))
    (define (delete-environment! (r Renderer) (env EnvironmentId)) (→ Unit)
      (release-environment (● r context gpu)
                           (found (● r resources environments) (● env id) "environment"))
      (set! (● r resources environments)
            (table-remove (● r resources environments) (show (● env id))))
      (traced (● r config) "deleteEnvironment" (id-args (● env id)) (Nil)))

    ;; A ground field of `w` by `h` texels the ground materials read where
    ;; `frame` places it. RG encodes signed X/Z normal detail, B standing
    ;; water, A compacted or damp soil; a zero texel is untouched ground.
    (define (create-field! (r Renderer) (w I32) (h I32) (frame Vec4f)) (→ FieldId)
      (let ((id (fresh-id (● r resources))))
        (set! (● r resources fields)
              (table-set (● r resources fields)
                         (show id)
                         (make-ground (● r context gpu) w h frame)))
        (traced (● r config) "createField"
                (trace-object (list (trace-field "id" (JsonInteger id))
                                    (trace-field "width" (JsonInteger (i32->i64 w)))
                                    (trace-field "height" (JsonInteger (i32->i64 h)))
                                    (trace-field "frame" (v4-json frame))))
                (Nil))
        (new FieldId (id id))))
    ;; The texture a program paints the field into.
    (define (field-plane (r Renderer) (field FieldId)) (→ Plane)
      (● (found (● r resources fields) (● field id) "ground field") plane))

    (define (tile-region (res RenderResources) (id I64) (side I64) (cols I64) (tile I64))
      (→ TextureCopy)
      (new TextureCopy
        (texture (● (found (● res fields) id "ground field") plane texture))
        (mip 0)
        (layer 0)
        (x (i64->i32 (* side (remainder tile cols))))
        (y (i64->i32 (* side (quotient tile cols))))))
    (define (tile-pitch (side I64)) (→ I64) (* 256 (quotient (+ (* 4 side) 255) 256)))
    ;; A trace's copy of the field's painted tiles, read back in one copy;
    ;; the rows keep WebGPU's padding so the trace replays on any device.
    (define (capture-field-tiles! (r Renderer)
                                  (field FieldId)
                                  (side I64)
                                  (cols I64)
                                  (tiles (List I64)))
      (→ Unit)
      (match (● r config trace)
        ((None) (unit))
        ((Some out)
         (unless (null? tiles)
           (let* ((gpu (● r context gpu)) (pitch (tile-pitch side)) (stride (* pitch side))
                  (bytes (i64->i32 (* (length tiles) stride))) (edge (i64->i32 side))
                  (buffer ((● gpu create-buffer)
                           (new BufferDescriptor (label "trace/field-tiles") (size bytes)
                                (usage (list (CopyDst) (MapRead))))))
                  (encoder ((● gpu create-command-encoder))))
             (for-each (lambda (i)
                         ((● gpu copy-texture-to-buffer) encoder
                          (tile-region (● r resources) (● field id) side cols (list-ref tiles i))
                          buffer (i64->i32 (* i stride)) (i64->i32 pitch) edge edge))
                       (iota (length tiles)))
             ((● gpu submit) (list ((● gpu finish) encoder)))
             (let ((pixels ((● gpu read-buffer) buffer 0 bytes)))
               ((● gpu destroy) (BufferObject buffer))
               (write-command! out "updateFieldTiles"
                               (trace-object (list (trace-field "id" (JsonInteger (● field id)))
                                                   (trace-field "side" (JsonInteger side))
                                                   (trace-field "columns" (JsonInteger cols))
                                                   (trace-field "tiles"
                                                                (JsonArray
                                                                 (map JsonInteger tiles)))))
                               (list pixels))))))))
    (define (update-tiles! (c RenderContext) (res RenderResources) (id I64) (cmd ApiCommand))
      (→ Unit)
      (let* ((a (● cmd args))
             (side (trace-int (trace-member a "side")))
             (cols (trace-int (trace-member a "columns")))
             (tiles (map trace-int (trace-array (trace-member a "tiles"))))
             (data (command-block cmd 0))
             (pitch (tile-pitch side)) (stride (* pitch side)) (edge (i64->i32 side)))
        (unless (and (> side 0)
                     (<= side 16384)
                     (> cols 0)
                     (= (array-length data) (* stride (length tiles))))
          (panic "invalid ground field tiles"))
        (for-each (lambda (i)
                    ((● c gpu write-texture) (tile-region res id side cols (list-ref tiles i))
                     (i64->i32 pitch) edge edge (subarray data (* i stride) (* (+ i 1) stride))))
                  (iota (length tiles)))))

    ;; ---- A frame ----

    ;; Each draw's instances: their bones, in the scene's order, and a record
    ;; each, naming its first bone, its frame, and its mesh's skin.
    (define (placed-draws (c RenderContext) (res RenderResources) (draws (List Draw)))
      (→ (List Instanced))
      (let loop ((left draws) (bone 0) (record 0) (bones (Nil)) (records (Nil)) (out (Nil)))
        (match left
          ((Nil)
           (unless (null? bones)
             (write-bones! (● c gpu)
                           (● c forward)
                           (pack (ann (shape) (Shape Mat4x4f)) (concatenate (reverse bones))))
             (write-records! (● c gpu)
                             (● c forward)
                             (pack placing-shape (concatenate (reverse records)))))
           (reverse out))
          ((Cons d rest)
           (let* ((m (found (● res meshes) (● d mesh id) "mesh"))
                  (p (found (● res palettes) (● m palette) "palette"))
                  (n (+ 1 (match (● m model skin) ((Some s) (● s joints)) ((None) 0))))
                  (k (length (● d frames)))
                  (skinned (match (● m model skin) ((Some s) (● s vertices)) ((None) 0)))
                  (fewest (fold-left (lambda (low table) (min low (length table)))
                                     9223372036854775807 (● p palette frames))))
             (unless (= (length (● d bones)) (* k n))
               (panic "a draw needs its mesh's bones for each instance"))
             (unless (every? (lambda (f) (and (>= f 0) (< f fewest))) (● d frames))
               (panic "a frame ID names no frame of the mesh's materials"))
             (loop rest (+ bone (* k n)) (+ record k)
                   (Cons (● d bones) bones)
                   (Cons (map-indexed (lambda (i f)
                                        (new Placing
                                          (bone (i64->i32 (+ bone (* i n))))
                                          (frame (i64->i32 f))
                                          (influence (i64->i32 (● m influence)))
                                          (prefix (i64->i32 (- (● m model vertex-count) skinned)))))
                                      (● d frames))
                         records)
                   (Cons
                    (new Instanced (model (● m model)) (bound (● p bound)) (first (i64->i32 record))
                         (count (i64->i32 k)) (roots (every-nth (● d bones) n)))
                    out)))))))
    (define (every-nth (items (List T)) (n I64)) (→ (List T)) (∀ (T))
      (match items
        ((Nil) (Nil))
        ((Cons first _) (Cons first (every-nth (list-drop items n) n)))))

    ;; A light placed by a transform: its position moved, its axis turned.
    (define (placed-light (m Mat4x4f) (p Punctual)) (→ Punctual)
      (let* ((at (● p position)) (axis (● p axis))
             (moved (product-column m (v4 (● at x) (● at y) (● at z) 1.0)))
             (turned (product-column m (v4 (● axis x) (● axis y) (● axis z) 0.0)))
             (length (f64->f32 (sqrt (f32->f64 (+ (* (● turned x) (● turned x))
                                                  (+ (* (● turned y) (● turned y))
                                                     (* (● turned z) (● turned z)))))))))
        (new Punctual
          (position (v4 (● moved x) (● moved y) (● moved z) (● at w)))
          (intensity (● p intensity))
          (axis (if (or (< (● axis w) 0.0) (= length 0.0))
                    axis
                    (v4 (/ (● turned x) length)
                        (/ (● turned y) length)
                        (/ (● turned z) length)
                        (● axis w)))))))
    ;; The frame's light grid, binned again only when it places other
    ;; fixtures or more moving lights than it has room for, then its moving
    ;; lights; and whether any light shades the frame.
    (define (light-inputs! (c RenderContext) (res RenderResources) (draws (List LightDraw)))
      (→ (Pair Plane Bool))
      (let* ((gpu (● c gpu))
             (fixed (filter (lambda (d) (match (found (● res lights) (● d lights id) "lights")
                                          ((Fixtures _) #t) (_ #f)))
                            draws))
             (fixtures (concatenate (map (lambda (d)
                                           (match (found (● res lights) (● d lights id) "lights")
                                             ((Fixtures lights)
                                              (map (lambda (l) (placed-light (● d transform) l))
                                                   lights))
                                             (_ (Nil))))
                                         fixed)))
             (moving (concatenate (map (lambda (d)
                                         (match (found (● res lights) (● d lights id) "lights")
                                           ((Moving lights)
                                            (map (lambda (l) (placed-light (● d transform) l))
                                                 lights))
                                           (_ (Nil))))
                                       draws)))
             (key (serialize fixed))
             (grid (match (● c grid)
                     ((Some g) (if (and (bytes=? (● g key) key) (<= (length moving) (● g capacity)))
                                   g
                                   (rebinned! c key fixtures (length moving))))
                     ((None) (rebinned! c key fixtures (length moving))))))
        (update-moving-lights! gpu (● grid grid) moving)
        (new Pair
          (first (● grid grid plane))
          (second (not (and (null? fixtures) (null? moving)))))))
    (define (rebinned! (c RenderContext) (key Bytes) (fixtures (List Punctual)) (moving I64))
      (→ Grid)
      (match (● c grid) ((Some old) (release-plane (● c gpu) (● old grid plane))) ((None) (unit)))
      (let* ((capacity (min 2730 (max 8 (* 2 moving))))
             (g (new Grid
                  (key key)
                  (grid (light-grid (● c gpu) fixtures capacity))
                  (capacity capacity))))
        (set! (● c grid) (Some g))
        g))
    (define (bytes=? (a Bytes) (b Bytes)) (→ Bool)
      (and (= (array-length a) (array-length b))
           (every? (lambda (i) (= (u8->i32 (array-ref a i)) (u8->i32 (array-ref b i))))
                   (iota (array-length a)))))

    (define (checked (s Scene)) (→ Scene)
      (let ((w (● s width)) (h (● s height)) (samples (● s samples)) (cascade (● s cascade)))
        (unless (and (> w 0) (<= w 16384) (> h 0) (<= h 16384) (or (= samples 1) (= samples 4))
                     (> (● s exposure) 0.0) (>= cascade -1) (<= cascade 2))
          (panic "invalid scene"))
        s))
    ;; A frame encoded: the forward context sized and toned for it, its
    ;; draws placed and its lights binned, then its passes.
    (define (encode! (c RenderContext) (res RenderResources) (s Scene) (encoder GpuCommandEncoder))
      (→ Plane)
      (let* ((gpu (● c gpu)) (s (checked s))
             (f (resize-forward gpu (● c forward) (● s width) (● s height) (● s samples))))
        (unless (string=? (tone-name (● s tone)) (tone-name (● c tone)))
          (retone-forward! gpu f (● s tone))
          (set! (● c tone) (● s tone)))
        (set-directional-lights! gpu f (● s directional))
        (set! (● f inspect) (● s cascade))
        (set! (● f shading) (● s shading))
        (let* ((draws (placed-draws c res (● s draws)))
               (lights (light-inputs! c res (● s lights)))
               (ground (match (● s field)
                         ((Some field) (found (● res fields) (● field id) "ground field"))
                         ((None) (● c bare))))
               (env
                (Environment-sun-set (found (● res environments) (● s environment id) "environment")
                                     (● s sun))))
          (draw-forward gpu encoder f draws env (● lights first) (● lights second) ground
                        (● s camera) (● s exposure) (● s shadows)))))
    (define (completed! (c RenderContext) (p Plane) (s Scene)) (→ Plane)
      (set! (● c image) (Some p))
      (set! (● c width) (● s width))
      (set! (● c height) (● s height))
      p)
    (define (draw! (c RenderContext) (res RenderResources) (s Scene)) (→ Plane)
      (let* ((encoder ((● c gpu create-command-encoder)))
             (p (encode! c res s encoder)))
        ((● c gpu submit) (list ((● c gpu finish) encoder)))
        (completed! c p s)))
    (define (render! (r Renderer) (s Scene)) (→ Plane)
      (let ((p (draw! (● r context) (● r resources) s)))
        (traced (● r config) "render" (trace-object (Nil)) (list (serialize s)))
        p))
    ;; A frame drawn and composed onto `surface` in one submission.
    (define (present-render! (r Renderer) (s Scene) (surface Image)) (→ Unit)
      (let* ((c (● r context)) (encoder ((● c gpu create-command-encoder)))
             (p (encode! c (● r resources) s encoder)))
        (present! (● c gpu) (compositor! c) encoder (● p view) surface)
        ((● c gpu submit) (list ((● c gpu finish) encoder)))
        (completed! c p s)
        (traced (● r config) "render" (trace-object (Nil)) (list (serialize s)))))

    ;; Made for the surface's format with the first frame presented; a
    ;; replay presents none.
    (define (compositor! (c RenderContext)) (→ Compositor)
      (match (● c compositor)
        ((Some blit) blit)
        ((None) (let ((p (make-compositor (● c gpu) (● c surface-format))))
                  (set! (● c compositor) (Some p))
                  p))))
    (define (renderer-forward (r Renderer)) (→ Forward) (● r context forward))
    (define (renderer-output (r Renderer)) (→ Plane)
      (match (● r context image) ((Some p) p) (_ (panic "renderer has no completed frame"))))
    (define (renderer-size (r Renderer)) (→ (Pair I32 I32))
      (new Pair (first (● r context width)) (second (● r context height))))

    (define (release-renderer! (r Renderer)) (→ Unit)
      (let ((gpu (● r context gpu)) (res (● r resources)) (c (● r context)))
        (for-each (lambda (id) (remove-mesh! c res (string->id id))) (table-keys (● res meshes)))
        (for-each (lambda (env) (release-environment gpu env)) (table-values (● res environments)))
        (for-each (lambda (g) (release-ground gpu g)) (table-values (● res fields)))
        (match (● c grid) ((Some g) (release-plane gpu (● g grid plane))) ((None) (unit)))
        (release-ground gpu (● c bare))
        (release-unpacker gpu (● res unpacker))
        (match (● c compositor) ((Some p) (release-compositor gpu p)) (_ (unit)))
        (release-forward gpu (● c forward))
        (set! (● res environments) (empty-table))
        (set! (● res fields) (empty-table))
        (set! (● res lights) (empty-table))
        (set! (● c grid) (None))
        (set! (● c compositor) (None))
        (set! (● c image) (None))))
    (define (string->id (key String)) (→ I64)
      (match (string->i64 key) ((Some n) n) ((None) (panic "invalid renderer resource key"))))

    ;; ---- Replay ----

    (define (apply-command! (c RenderContext) (res RenderResources) (cmd ApiCommand)) (→ Unit)
      (let* ((op (● cmd op)) (args (● cmd args)) (gpu (● c gpu))
             (at (lambda ((k String)) (→ Json) (trace-member args k)))
             (id (lambda () (trace-int (at "id"))))
             (n (lambda ((k String)) (→ I32) (i64->i32 (trace-int (at k))))))
        (cond
         ((string=? op "createMesh")
          (let ((key (new-id res (id))) (shares (trace-int (at "shares"))))
            (add-mesh! c res key (if (< shares 0) (None) (Some (new MeshId (id shares))))
                       (restore-mesh cmd) (Nil))))
         ((string=? op "deleteMesh") (remove-mesh! c res (id)))
         ((string=? op "setFrames") (reframe! c res (id) (command-value cmd 0)))
         ((string=? op "createFixtures")
          (add-lights! res (new-id res (id)) (Fixtures (command-value cmd 0)))
          (unit))
         ((string=? op "createMovingLights")
          (add-lights! res (new-id res (id)) (Moving (command-value cmd 0)))
          (unit))
         ((string=? op "deleteLights")
          (set! (● res lights) (table-remove (● res lights) (show (id)))))
         ((string=? op "createEnvironment")
          (let ((key (new-id res (id)))
                (disc (match (at "disc")
                        ((JsonNumber x) x)
                        ((JsonInteger x) (i64->f64 x))
                        (_ (panic "invalid sun disc")))))
            (set! (● res environments)
                  (table-set (● res environments) (show key)
                             (make-environment
                               gpu
                               (command-block cmd 0)
                               (json-v3 (at "sun"))
                               (json-v3 (at "color"))
                               disc)))))
         ((string=? op "deleteEnvironment")
          (release-environment gpu (found (● res environments) (id) "environment"))
          (set! (● res environments) (table-remove (● res environments) (show (id)))))
         ((string=? op "createField")
          (let ((key (new-id res (id))))
            (set! (● res fields) (table-set (● res fields) (show key)
                                            (make-ground gpu
                                                         (n "width")
                                                         (n "height")
                                                         (json-v4 (at "frame")))))))
         ((string=? op "updateFieldTiles") (update-tiles! c res (id) cmd))
         ((string=? op "render") (draw! c res (command-value cmd 0)) (unit))
         (else (panic (string-append "unknown renderer command: " op))))))))
