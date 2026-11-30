;; The forward renderer: it creates what frames draw, on its device, and
;; draws one `Renderer-Frame` at a time.
;;
;; Resources are palettes of materials and images, meshes, sets of lights,
;; directional lights and the shadow cascades of those that cast them, and
;; skies. Each is made whole and never changes. Meshes, light sets,
;; directional lights and skies are made under names, which frames use;
;; a palette is a handle, which meshes are made with.
;;
;; A program disposes of a resource explicitly with `dispose!`, which lets
;; its GPU objects go and turns its handle into a tombstone. Every holder
;; names a resource through that one shared handle, and handles are never
;; reused, so any later use of a disposed resource fails, saying what was
;; disposed: a frame that names it, or a mesh whose palette it was. A name
;; whose resource was disposed may be given to a new one. Releasing the
;; renderer disposes what is left.
;;
;;   (let* ((r (make-renderer gpu (None)))
;;          (box (create-gltf-mesh! r "box" gltf read (None))))
;;     (create-sky! r "sky" (daylight-bytes 1))
;;     (render! r (renderer-frame camera w h 1 1.0 (Photographic) "sky"
;;                                (list (new Draw (mesh "box") (bones (list identity-bone))
;;                                           (frames (list 0))))))
;;     (dispose! r box))
;;
;; The renderer keeps every palette's frames in one table and every skin's
;; influences in one buffer, laid out again when a palette or a skinned
;; mesh comes or goes; the GPU reads only indices into them.
;;
;; A renderer made with an output port records each resource it makes, as
;; what it was made from, each disposal, and each frame it draws
;; (`(snail shell graphics renderer)`); `replay!` makes and draws them again
;; on any device.
(define-library (snail shell graphics renderer)
  (export
   Renderer
   Recording
   recording-to
   make-renderer
   release-renderer!
   Handle
   handle-id
   handle-name
   handle-value
   dispose!
   Palette-Resource
   Palette-Source
   create-palette!
   create-gltf-palette!
   Mesh-Resource
   create-mesh!
   create-gltf-mesh!
   create-scene-mesh!
   mesh-bounds
   mesh-counts
   Light-Set
   Fixtures
   Moving
   create-light-set!
   Directional-Light
   create-directional-light!
   Sky
   create-sky!
   Renderer-Frame
   Renderer-Frame-shining-set
   Renderer-Frame-lights-set
   Renderer-Frame-shading-set
   Renderer-Frame-cascade-set
   renderer-frame
   Draw
   Placed-Lights
   Shining
   render!
   present-render!
   renderer-output
   renderer-size
   renderer-forward
   replay!
   Entry
   write-entry!
   read-entries!)
  (import
   (snail core base)
   (snail core io)
   (snail core table)
   (snail shell wire)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics gltf)
   (only (snail shell game rigid-body) V3 v3)
   (snail shell graphics forward)
   (snail shell base64)
   (snail shell json))
  (begin

    ;; ---- Handles and tombstones ----

    ;; What a resource is on the device, or, once disposed, its tombstone.
    (enum (State T)
      (Live ((value T)))
      (Disposed))
    ;; A resource as every holder names it: its ID, never reused; the kind
    ;; of thing it is and its name, for what a tombstone says; and the one
    ;; slot every alias shares, which holds its state and what lets its GPU
    ;; objects go. The handle is an enum whose case this library does not
    ;; export, so a holder neither makes one, nor reads or changes what it
    ;; holds: only `dispose!` turns its slot into a tombstone, and nothing
    ;; brings one back.
    (record (Slot T)
      ((state (State T))
       (release (Fn T → Unit ! IO))))
    (enum (Handle T)
      (Handle-Of
       ((id I64)
        (kind String)
        (name String)
        (slot (Slot T)))))
    (define (handle-id (h (Handle T))) (→ I64) (∀ (T))
      (match h
        ((Handle-Of id _ _ _) id)))
    (define (handle-name (h (Handle T))) (→ String) (∀ (T))
      (match h
        ((Handle-Of _ _ name _) name)))
    (define (handle-slot (h (Handle T))) (→ (Slot T)) (∀ (T))
      (match h
        ((Handle-Of _ _ _ slot) slot)))
    (define (described (h (Handle T))) (→ String) (∀ (T))
      (match h
        ((Handle-Of id kind name _)
         (string-append kind (if (= name "") "" (string-append " " name))
                        " (" (repr id) ")"))))
    ;; What a live resource is; a tombstone's use fails.
    (define (handle-value (h (Handle T))) (→ T) (∀ (T))
      (match (● (handle-slot h) state)
        ((Live v) v)
        ((Disposed) (panic (string-append (described h) " was disposed, and is used")))))
    (define (live? (h (Handle T))) (→ Bool) (∀ (T))
      (match (● (handle-slot h) state) ((Live _) #t) ((Disposed) #f)))

    ;; ---- Frames ----

    ;; A mesh drawn k times: its n bones for each instance in turn, k·n in
    ;; all, bone 0 of each the instance's root, and each instance's material
    ;; frame, an index into each of its materials' frames.
    (record Draw
      ((mesh String)
       (bones (List Mat4x4f))
       (frames (List I64)))
      (deriving Serialize Deserialize))
    ;; A set of lights placed by a transform.
    (record Placed-Lights
      ((lights String)
       (transform Mat4x4f))
      (deriving Serialize Deserialize))
    ;; A directional light shining toward `direction` from the scene: its
    ;; irradiance, and the cosine of its disc's radius in the sky. The one
    ;; that casts shadows, or else the first, is the frame's key light; up
    ;; to three others shine unshadowed.
    (record Shining
      ((light String)
       (direction V3)
       (irradiance V3)
       (disc F64))
      (deriving Serialize Deserialize))
    ;; Everything one frame draws and how: the camera and the target's size,
    ;; samples, exposure and tone curve; the sky and the directional lights;
    ;; the shading and the cascade to inspect, -1 for none; the lights
    ;; placed; and the draws.
    (record Renderer-Frame
      ((camera Camera-3D)
       (width I32)
       (height I32)
       (samples I32)
       (exposure F32)
       (tone Tone)
       (sky String)
       (shining (List Shining))
       (shading Shading)
       (cascade I32)
       (lights (List Placed-Lights))
       (draws (List Draw)))
      (deriving Serialize Deserialize))
    ;; A frame of no directional lights and no lights.
    (define (renderer-frame (camera Camera-3D)
                            (w I32)
                            (h I32)
                            (samples I32)
                            (exposure F32)
                            (tone Tone)
                            (sky String)
                            (draws (List Draw)))
      (→ Renderer-Frame)
      (new Renderer-Frame
        (camera camera) (width w) (height h) (samples samples) (exposure exposure) (tone tone)
        (sky sky) (shining (Nil)) (shading (Metallic-Roughness)) (cascade -1) (lights (Nil))
        (draws draws)))

    ;; ---- Resources ----

    ;; What a palette is made from: its materials, its images' bytes, and
    ;; at least one frame for each material.
    (record Palette-Source
      ((materials (List Material))
       (images (List Bytes))
       (frames (List (List Material-Frame))))
      (deriving Serialize Deserialize))
    ;; A palette, and its materials bound, each holding where its frames
    ;; begin in the frame table.
    (record Palette-Resource
      ((palette Palette)
       (bound (Array Bound-Material))))

    ;; What a mesh is made from: its buffers, where each starts, its
    ;; placements, its skin, and its palette's ID.
    (record Buffer-Bytes
      ((start I64)
       (bytes Bytes))
      (deriving Serialize Deserialize))
    (record Mesh-Source
      ((size I64)
       (buffers (List Buffer-Bytes))
       (placed (List Placed))
       (skin (Option Skin-Layout))
       (palette I64))
      (deriving Serialize Deserialize))
    ;; A mesh's geometry; the palette it draws with, and whether that is its
    ;; own, which it disposes of with itself; how many frames each of its
    ;; materials has at least; its bones per instance; where its skin's
    ;; influences begin, or -1; and how many of its vertices come before
    ;; the skinned ones.
    (record Mesh-Resource
      ((model Model)
       (palette (Handle Palette-Resource))
       (owns-palette Bool)
       (frames I64)
       (bones I64)
       (influence I64)
       (prefix I64)))

    ;; Fixtures, binned into the light grid once for as long as frames place
    ;; the same ones; or moving lights, such as a car's lamps, which one
    ;; transform places together and a frame writes again.
    (enum Light-Set
      (Fixtures ((lights (List Punctual))))
      (Moving ((lights (List Punctual))))
      (deriving Serialize Deserialize))

    ;; A directional light, and the cascades of its shadows when it casts
    ;; them. A frame says where it points and how bright it is.
    (record Directional-Light
      ((cascades (Option Cascades))))

    ;; What a recording holds of each resource made, by its ID, and of each
    ;; disposal.
    (enum Change
      (Palette-Made ((id I64) (source Palette-Source)))
      (Mesh-Made ((id I64) (name String) (source Mesh-Source) (owns Bool)))
      (Lights-Made ((id I64) (name String) (lights Light-Set)))
      (Directional-Made ((id I64) (name String) (shadows (Option I32))))
      (Sky-Made ((id I64) (name String) (baked Bytes)))
      (Dispose ((id I64)))
      (deriving Serialize Deserialize))

    ;; ---- Renderers ----

    ;; The light grid binned for a frame's fixtures, which it keeps for as
    ;; long as frames place the same ones.
    (record Grid
      ((key Bytes)
       (grid Light-Grid)
       (capacity I64)))
    ;; The device: the forward pipelines and context, the geometry unpacker
    ;; and the compositor; the port a recording is written to; the next
    ;; resource's ID; the live palettes, in the order they were made, and
    ;; every named resource, by kind and name; the light grid; the tone
    ;; curve; and the last frame's image and size.
    (record (Renderer G)
      ((gpu G)
       (format Texture-Format)
       (device (Forward-Device G))
       (forward (Forward G))
       (unpacker Unpacker)
       (compositor (Option Compositor))
       (recording (Option Recording))
       (next I64)
       (palettes (List (Handle Palette-Resource)))
       (meshes (Table (Handle Mesh-Resource)))
       (lights (Table (Handle Light-Set)))
       (directional (Table (Handle Directional-Light)))
       (skies (Table (Handle Sky)))
       (grid (Option Grid))
       (tone Tone)
       (image (Option Plane))
       (width I32)
       (height I32)))
    ;; A renderer on the device `gpu` asks for, before anything is made on
    ;; it.
    (define (make-renderer (gpu G) (recording (Option Recording)))
      (→ (Renderer G)) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((format (● (request-device gpu) format)) (device (make-forward-device gpu)))
        (new Renderer
          (gpu gpu)
          (format format)
          (device device)
          (forward (make-forward device (Photographic)))
          (unpacker (make-unpacker gpu))
          (compositor (None))
          (recording recording)
          (next 1)
          (palettes (Nil))
          (meshes (empty-table))
          (lights (empty-table))
          (directional (empty-table))
          (skies (empty-table))
          (grid (None))
          (tone (Photographic))
          (image (None)) (width 0) (height 0))))
    (define (live-in (table (Table (Handle T)))) (→ (List (Handle T))) (∀ (T))
      (filter live? (table-values table)))
    ;; Everything left disposed of, then the device's objects let go.
    (define (release-renderer! (r (Renderer G))) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((gpu (● r gpu)))
        (for-each discard! (live-in (● r meshes)))
        (for-each discard! (● r palettes))
        (for-each discard! (live-in (● r lights)))
        (for-each discard! (live-in (● r directional)))
        (for-each discard! (live-in (● r skies)))
        (match (● r grid) ((Some g) (release-plane gpu (● g grid plane))) ((None) (unit)))
        (match (● r compositor) ((Some p) (release-compositor gpu p)) ((None) (unit)))
        (release-forward (● r forward))
        (release-forward-device (● r device))
        (release-unpacker gpu (● r unpacker))
        (set! (● r image) (None))))
    ;; A recording asked for and not written is a failure of the program.
    (define (recorded (result (Result Unit Io-Error))) (→ Unit)
      (match result
        ((Ok _) (unit))
        ((Err error) (panic (string-append "recording the renderer: " (● error message))))))
    (define (recorded! (r (Renderer G)) (change Change)) (→ Unit) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (match (● r recording)
        ((Some out) (recorded (write-entry! out "resource" (serialize change))))
        ((None) (unit))))
    ;; A new handle, with the next ID.
    (define (made! (r (Renderer G))
                   (kind String)
                   (name String)
                   (value T)
                   (release (Fn T → Unit ! IO)))
      (→ (Handle T))
      (∀ (T G)) (⊨ (Gpu G))
      (let ((id (● r next)))
        (set! (● r next) (+ id 1))
        (Handle-Of id kind name (new Slot (state (Live value)) (release release)))))
    ;; The handle under its name, which no live resource may hold.
    (define (named (table (Table (Handle T))) (h (Handle T))) (→ (Table (Handle T))) (∀ (T))
      (match (table-ref table (handle-name h))
        ((Some old)
         (when (live? old)
           (match h
             ((Handle-Of _ kind name _)
              (panic (string-append "a " kind " named " name " exists"))))))
        ((None) (unit)))
      (table-set table (handle-name h) h))
    ;; The resource's handle a tombstone, then its GPU objects let go.
    (define (discard! (h (Handle T))) (→ Unit) (! IO) (∀ (T))
      (let ((value (handle-value h)) (slot (handle-slot h)))
        (set! (● slot state) (Disposed))
        ((● slot release) value)))
    (define (dispose! (r (Renderer G)) (h (Handle T))) (→ Unit) (! IO Suspend) (∀ (T G)) (⊨ (Gpu G))
      (discard! h)
      (recorded! r (Dispose (handle-id h))))

    ;; ---- Frame tables ----

    ;; Each palette's frames end to end, each material's after the one
    ;; before; a material's first frame is its base.
    (define (frame-bases (palettes (List (Handle Palette-Resource)))) (→ (List (List I64)))
      (reverse
       (● (fold-left (lambda (acc p)
                       (let ((tables (● (handle-value p) palette frames)))
                         (Pair (+ (● acc first) (length (concatenate tables)))
                               (Cons (reverse (● (fold-left (lambda (b t)
                                                              (Pair (+ (● b first) (length t))
                                                                    (Cons (● b first)
                                                                          (● b second))))
                                                            (Pair (● acc first) (Nil))
                                                            tables)
                                                 second))
                                     (● acc second)))))
                     (Pair 0 (Nil))
                     palettes)
          second)))
    ;; Every live palette's frames written as the frame table, and each of
    ;; its materials' uniforms told where its own begin.
    (define (lay-out-frames! (r (Renderer G))) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((palettes (● r palettes)))
        (unless (null? palettes)
          (write-frames! (● r forward)
                         (pack frame-shape
                               (concatenate
                                (map (lambda (p) (concatenate (● (handle-value p) palette frames)))
                                     palettes)))))
        (for-each (lambda (pair)
                    (let ((p (handle-value (● pair first))))
                      (rebase-palette! (● r gpu) (● p bound) (● p palette) (● pair second))))
                  (zip palettes (frame-bases palettes)))))
    ;; Every live skinned mesh's influences end to end, each mesh told where
    ;; its own begin.
    (define (lay-out-skins! (r (Renderer G))) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let loop ((left (live-in (● r meshes))) (at 0) (all (Nil)))
        (match left
          ((Nil)
           (unless (null? all) (write-influences! (● r forward) (array-concatenate (reverse all)))))
          ((Cons h rest)
           (let ((mesh (handle-value h)))
             (match (● mesh model skin)
               ((Some skin)
                (set! (● mesh influence) at)
                (loop rest (+ at (● skin vertices)) (Cons (● skin bytes) all)))
               ((None) (loop rest at all))))))))

    ;; ---- Palettes ----

    (define (palette-of-source! (r (Renderer G)) (id I64) (source Palette-Source))
      (→ (Handle Palette-Resource)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (unless (= id (● r next)) (panic "a recorded palette's ID is not the next one"))
      (let* ((palette
              (make-palette (● r gpu) (● source materials) (● source images) (● source frames)))
             (h (made! r "palette" ""
                       (new Palette-Resource
                         (palette palette)
                         (bound (bind-palette (● r device)
                                              palette
                                              (map (lambda (_) 0) (● source materials)))))
                       (lambda (p)
                         (release-materials (● r gpu) (● p bound))
                         (release-palette (● r gpu) (● p palette))
                         (set! (● r palettes) (filter live? (● r palettes)))
                         (lay-out-frames! r)))))
        (recorded! r (Palette-Made id source))
        (set! (● r palettes) (append (● r palettes) (list h)))
        (lay-out-frames! r)
        h))
    (define (create-palette! (r (Renderer G)) (source Palette-Source))
      (→ (Handle Palette-Resource)) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (palette-of-source! r (● r next) source))
    ;; A glTF's materials and images, with `frames`, or one that changes
    ;; nothing for each material.
    (define (create-gltf-palette! (r (Renderer G))
                                  (g Gltf)
                                  (read (Fn (List String) → (List Bytes) ! IO Suspend))
                                  (frames (Option (List (List Material-Frame)))))
      (→ (Handle Palette-Resource)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (let* ((files (model-files g read)) (materials (drawable-materials g)))
        (create-palette! r (new Palette-Source
                             (materials materials)
                             (images (gltf-images g files (model-buffers g files)))
                             (frames
                              (match frames ((Some f) f) ((None) (default-frames materials))))))))

    ;; ---- Meshes ----

    (define (source-gltf (s Mesh-Source) (materials (List Material))) (→ Gltf)
      (new Gltf
        (buffers (map (lambda (b) (new Buffer (source (Data-Source (● b bytes))) (start (● b start))
                                       (length (array-length (● b bytes)))))
                      (● s buffers)))
        (size (● s size))
        (images (Nil))
        (materials materials)
        (placed (● s placed))))
    (define (mesh-resource (model Model) (palette (Handle Palette-Resource)) (owns Bool))
      (→ Mesh-Resource)
      (new Mesh-Resource
        (model model)
        (palette palette)
        (owns-palette owns)
        (frames (fold-left (lambda (low table) (min low (length table))) 9223372036854775807
                           (● (handle-value palette) palette frames)))
        (bones (+ 1 (match (● model skin) ((Some s) (● s joints)) ((None) 0))))
        (influence -1)
        (prefix
         (- (● model vertex-count) (match (● model skin) ((Some s) (● s vertices)) ((None) 0))))))
    (define (mesh-of-source! (r (Renderer G)) (id I64) (name String) (s Mesh-Source)
                             (palette (Handle Palette-Resource)) (owns Bool))
      (→ (Handle Mesh-Resource)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (unless (= id (● r next)) (panic "a recorded mesh's ID is not the next one"))
      (let* ((p (● (handle-value palette) palette))
             (model (upload-model (● r gpu) (● r unpacker) (source-gltf s (● p materials))
                                  (map (lambda (b) (● b bytes)) (● s buffers)) p (● s skin)))
             (h (made! r "mesh" name (mesh-resource model palette owns)
                       (lambda (mesh)
                         (release-model (● r gpu) (● mesh model))
                         (when (● mesh owns-palette) (discard! (● mesh palette)))
                         (match (● mesh model skin)
                           ((Some _) (lay-out-skins! r))
                           ((None) (unit)))))))
        (set! (● r meshes) (named (● r meshes) h))
        (recorded! r (Mesh-Made id name s owns))
        (match (● model skin) ((Some _) (lay-out-skins! r)) ((None) (unit)))
        h))
    (define (mesh-source (g Gltf)
                         (read (Fn (List String) → (List Bytes) ! IO Suspend))
                         (palette (Handle Palette-Resource))
                         (skin (Option Skin-Layout)))
      (→ Mesh-Source) (! IO Suspend)
      (let ((buffers (model-buffers g (model-buffer-files g read))))
        (new Mesh-Source
          (size (● g size))
          (buffers (map (lambda (pair)
                          (new Buffer-Bytes (start (● pair first start)) (bytes (● pair second))))
                        (zip (● g buffers) buffers)))
          (placed (● g placed))
          (skin skin)
          (palette (handle-id palette)))))
    ;; A mesh of a glTF's placements, drawn with `palette`, and its skin,
    ;; whose joints follow each instance's root.
    (define (create-mesh! (r (Renderer G))
                          (name String)
                          (g Gltf)
                          (read (Fn (List String) → (List Bytes)))
                          (palette (Handle Palette-Resource))
                          (skin (Option Skin-Layout)))
      (→ (Handle Mesh-Resource)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (mesh-of-source! r (● r next) name (mesh-source g read palette skin) palette #f))
    ;; A mesh with a palette of its own glTF's materials, disposed of with
    ;; it. An authored asset's blended primitives must be convex shells,
    ;; which sorting each one whole draws correctly.
    (define (create-gltf-mesh! (r (Renderer G))
                               (name String)
                               (g Gltf)
                               (read (Fn (List String) → (List Bytes) ! IO Suspend))
                               (skin (Option Skin-Layout)))
      (→ (Handle Mesh-Resource)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (check-transparent-meshes g
                                (model-buffers g (model-buffer-files g read))
                                (drawable-materials g))
      (let ((palette (create-gltf-palette! r g read (None))))
        (mesh-of-source! r (● r next) name (mesh-source g read palette skin) palette #t)))
    ;; One mesh of every model a scene graph places, each placement baked in.
    (define (create-scene-mesh! (r (Renderer G))
                                (name String)
                                (read (Fn (List String) → (List Bytes) ! IO Suspend))
                                (node Scene-Node))
      (→ (Handle Mesh-Resource)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (create-gltf-mesh! r
                         name
                         (drawable
                          (scene-geometry node (lambda (path) (read-model-file read path))))
                         read (None)))
    (define (mesh-bounds (mesh (Handle Mesh-Resource))) (→ (Pair (List F64) (List F64)))
      (let ((model (● (handle-value mesh) model)))
        (Pair (● model low) (● model high))))
    ;; A mesh's vertices and triangles.
    (define (mesh-counts (mesh (Handle Mesh-Resource))) (→ (Pair I64 I64))
      (let ((model (● (handle-value mesh) model)))
        (Pair (● model vertex-count)
              (quotient (fold-left (lambda (n d) (+ n (i32->i64 (● d count)))) 0 (● model draws))
                        3))))

    ;; ---- Lights and skies ----

    (define (lights-of! (r (Renderer G)) (id I64) (name String) (lights Light-Set))
      (→ (Handle Light-Set)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (unless (= id (● r next)) (panic "a recorded light set's ID is not the next one"))
      (let ((h (made! r "light set" name lights (lambda (_) (unit)))))
        (set! (● r lights) (named (● r lights) h))
        (recorded! r (Lights-Made id name lights))
        h))
    (define (create-light-set! (r (Renderer G)) (name String) (lights Light-Set))
      (→ (Handle Light-Set)) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (lights-of! r (● r next) name lights))
    (define (directional-of! (r (Renderer G)) (id I64) (name String) (shadows (Option I32)))
      (→ (Handle Directional-Light)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (unless (= id (● r next)) (panic "a recorded directional light's ID is not the next one"))
      (match shadows
        ((Some side)
         (unless (and (>= side 64) (<= side 8192)) (panic "invalid shadow cascade size")))
        ((None) (unit)))
      (let ((h (made! r "directional light" name
                      (new Directional-Light (cascades (match shadows
                                                         ((Some side)
                                                          (Some (make-cascades (● r gpu) side)))
                                                         ((None) (None)))))
                      (lambda (l) (match (● l cascades)
                                    ((Some c) (release-cascades (● r gpu) c))
                                    ((None) (unit)))))))
        (set! (● r directional) (named (● r directional) h))
        (recorded! r (Directional-Made id name shadows))
        h))
    ;; A directional light, and the cascades of its shadows, `side` texels
    ;; square, when it casts them.
    (define (create-directional-light! (r (Renderer G)) (name String) (shadows (Option I32)))
      (→ (Handle Directional-Light)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (directional-of! r (● r next) name shadows))
    (define (sky-of! (r (Renderer G)) (id I64) (name String) (bytes Bytes))
      (→ (Handle Sky)) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (unless (= id (● r next)) (panic "a recorded sky's ID is not the next one"))
      (let ((h (made! r
                      "sky"
                      name
                      (make-sky (● r gpu) bytes)
                      (lambda (sky) (release-sky (● r gpu) sky)))))
        (set! (● r skies) (named (● r skies) h))
        (recorded! r (Sky-Made id name bytes))
        h))
    ;; A sky from its baked bytes.
    (define (create-sky! (r (Renderer G)) (name String) (bytes Bytes))
      (→ (Handle Sky)) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (sky-of! r (● r next) name bytes))

    ;; ---- Instances ----

    ;; The live resource a frame names.
    (define (named-value (table (Table (Handle T))) (name String) (what String)) (→ T) (∀ (T))
      (match (table-ref table name)
        ((Some h) (handle-value h))
        ((None) (panic (string-append "the renderer has no " what " named " name)))))
    ;; Each draw's instances: their bones, in the frame's order, and a
    ;; record each, naming its first bone, its frame, and its mesh's skin.
    (define (placed-draws (r (Renderer G)) (draws (List Draw)))
      (→ (List Instanced)) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let loop ((left draws) (bone 0) (record 0) (bones (Nil)) (records (Nil)) (out (Nil)))
        (match left
          ((Nil)
           (unless (null? bones)
             (write-bones! (● r forward)
                           (pack (ann (shape) (Shape Mat4x4f)) (concatenate (reverse bones))))
             (write-records! (● r forward) (pack placing-shape (concatenate (reverse records)))))
           (reverse out))
          ((Cons d rest)
           (let* ((mesh (named-value (● r meshes) (● d mesh) "mesh"))
                  (n (● mesh bones))
                  (k (length (● d frames))))
             (checked-draw d mesh)
             (loop rest (+ bone (* k n)) (+ record k) (Cons (● d bones) bones)
                   (Cons (instance-records d mesh bone) records)
                   (Cons (new Instanced
                           (model (● mesh model))
                           (bound (● (handle-value (● mesh palette)) bound))
                           (first (i64->i32 record))
                           (count (i64->i32 k))
                           (roots (every-nth (● d bones) n)))
                         out)))))))
    ;; A draw gives k·n bones, and frame IDs every material of its mesh has.
    (define (checked-draw (d Draw) (mesh Mesh-Resource)) (→ Unit)
      (unless (= (length (● d bones)) (* (length (● d frames)) (● mesh bones)))
        (panic "a draw needs its mesh's bones for each instance"))
      (unless (every? (lambda (f) (and (>= f 0) (< f (● mesh frames)))) (● d frames))
        (panic "a frame ID names no frame of the mesh's materials")))
    (define (instance-records (d Draw) (mesh Mesh-Resource) (bone I64)) (→ (List Placing))
      (map-indexed (lambda (i f)
                     (new Placing
                       (bone (i64->i32 (+ bone (* i (● mesh bones)))))
                       (frame (i64->i32 f))
                       (influence (i64->i32 (● mesh influence)))
                       (prefix (i64->i32 (● mesh prefix)))))
                   (● d frames)))
    (define (every-nth (items (List T)) (n I64)) (→ (List T)) (∀ (T))
      (match items
        ((Nil) (Nil))
        ((Cons first _) (Cons first (every-nth (list-drop items n) n)))))

    ;; ---- Lights ----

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
                    (v4 (/ (● turned x) length) (/ (● turned y) length) (/ (● turned z) length)
                        (● axis w)))))))
    ;; A placement, the handle its name is now, and what that holds.
    (record Placement
      ((placed Placed-Lights)
       (handle (Handle Light-Set))
       (lights Light-Set)))
    (define (resolved-lights (r (Renderer G)) (placements (List Placed-Lights)))
      (→ (List Placement))
      (∀ (G))
      (⊨ (Gpu G))
      (map (lambda (p)
             (match (table-ref (● r lights) (● p lights))
               ((Some h) (new Placement (placed p) (handle h) (lights (handle-value h))))
               ((None)
                (panic (string-append "the renderer has no light set named " (● p lights))))))
           placements))
    (define (fixture? (p Placement)) (→ Bool)
      (match (● p lights) ((Fixtures _) #t) ((Moving _) #f)))
    (define (placed (fixed Bool) (resolved (List Placement))) (→ (List Punctual))
      (concatenate
       (map (lambda (p)
              (match (● p lights)
                ((Fixtures lights)
                 (map (lambda (l) (placed-light (● p placed transform) l)) lights))
                ((Moving lights)
                 (map (lambda (l) (placed-light (● p placed transform) l)) lights))))
            (filter (lambda (p) (if fixed (fixture? p) (not (fixture? p)))) resolved))))
    ;; The frame's light grid, binned again only when it places other
    ;; fixtures, by their handles, or more moving lights than it has room
    ;; for, then its moving lights; and whether any light shades the frame.
    (define (light-inputs! (r (Renderer G)) (placements (List Placed-Lights)))
      (→ (Pair Plane Bool)) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((resolved (resolved-lights r placements))
             (fixtures (placed #t resolved))
             (moving (placed #f resolved))
             (key (serialize
                   (map (lambda (p) (new Placed-Lights (lights (repr (handle-id (● p handle))))
                                         (transform (● p placed transform))))
                        (filter fixture? resolved))))
             (grid (match (● r grid)
                     ((Some g) (if (and (bytes=? (● g key) key) (<= (length moving) (● g capacity)))
                                   g
                                   (rebinned! r key fixtures (length moving))))
                     ((None) (rebinned! r key fixtures (length moving))))))
        (update-moving-lights! (● r gpu) (● grid grid) moving)
        (Pair (● grid grid plane) (not (and (null? fixtures) (null? moving))))))
    (define (rebinned! (r (Renderer G)) (key Bytes) (fixtures (List Punctual)) (moving I64))
      (→ Grid) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (match (● r grid) ((Some old) (release-plane (● r gpu) (● old grid plane))) ((None) (unit)))
      (let* ((capacity (min 2730 (max 8 (* 2 moving))))
             (g (new Grid
                  (key key)
                  (grid (light-grid (● r gpu) fixtures capacity))
                  (capacity capacity))))
        (set! (● r grid) (Some g))
        g))
    (define (bytes=? (a Bytes) (b Bytes)) (→ Bool)
      (and (= (array-length a) (array-length b))
           (every? (lambda (i) (= (u8->i32 (array-ref a i)) (u8->i32 (array-ref b i))))
                   (iota (array-length a)))))

    ;; Each directional light shining, with its cascades: the one casting
    ;; shadows, or else the first, is the key light, and the others shine
    ;; unshadowed.
    (record Shining-Slot
      ((shining Shining)
       (cascades (Option Cascades))))
    (define (resolved-shining (r (Renderer G)) (shining (List Shining)))
      (→ (Pair (Option Shining-Slot) (List Shining-Slot))) (∀ (G)) (⊨ (Gpu G))
      (let* ((lit (map (lambda (s)
                         (new Shining-Slot
                           (shining s)
                           (cascades
                            (● (named-value (● r directional) (● s light) "directional light")
                               cascades))))
                       shining))
             (shadowed (filter (lambda (l) (match (● l cascades) ((Some _) #t) ((None) #f))) lit)))
        (unless (<= (length shadowed) 1)
          (panic "a frame's directional lights cast at most one shadow"))
        (match (match shadowed ((Nil) lit) (_ shadowed))
          ((Cons key _)
           (Pair (Some key)
                 (filter (lambda (l) (not (= (● l shining light) (● key shining light))))
                         lit)))
          ((Nil) (Pair (None) (Nil))))))
    (define (key-light (key (Option Shining-Slot))) (→ Key-Light)
      (match key
        ((Some l) (let ((k (● l shining)))
                    (new Key-Light
                      (direction (● k direction))
                      (color (● k irradiance))
                      (disc (● k disc))
                      (cascades (● l cascades)))))
        ((None) (new Key-Light (direction (v3 0.0 1.0 0.0)) (color (v3 0.0 0.0 0.0)) (disc 1.0)
                     (cascades (None))))))
    (define (beams (others (List Shining-Slot))) (→ (List Beam))
      (map (lambda (l)
             (new Beam (direction (● l shining direction)) (irradiance (● l shining irradiance))))
           others))

    ;; ---- Drawing ----

    (define (tone-name (t Tone)) (→ String)
      (match t ((Filmic) "filmic") ((Neutral) "neutral") (_ "photographic")))
    (define (checked (f Renderer-Frame)) (→ Renderer-Frame)
      (let ((w (● f width)) (h (● f height)) (samples (● f samples)) (cascade (● f cascade)))
        (unless (and (> w 0) (<= w 16384) (> h 0) (<= h 16384) (or (= samples 1) (= samples 4))
                     (> (● f exposure) 0.0) (>= cascade -1) (<= cascade 2))
          (panic "invalid renderer frame"))
        f))
    ;; A frame encoded: the forward context sized and toned for it, its
    ;; draws placed and its lights binned, then its passes.
    (define (encode! (r (Renderer G)) (f Renderer-Frame) (encoder Gpu-Command-Encoder))
      (→ Plane) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((f (checked f))
             (forward (resize-forward! (● r forward) (● f width) (● f height) (● f samples)))
             (shining (resolved-shining r (● f shining)))
             (key (key-light (● shining first))))
        (unless (= (tone-name (● f tone)) (tone-name (● r tone)))
          (retone-forward! forward (● f tone))
          (set! (● r tone) (● f tone)))
        (set-directional-lights! forward (beams (● shining second)))
        (set! (● forward inspect) (● f cascade))
        (set! (● forward shading) (● f shading))
        (let* ((draws (placed-draws r (● f draws)))
               (lights (light-inputs! r (● f lights))))
          (draw-forward encoder forward draws (named-value (● r skies) (● f sky) "sky") key
                        (● lights first) (● lights second) (● f camera) (● f exposure)))))
    (define (completed! (r (Renderer G)) (p Plane) (f Renderer-Frame))
      (→ Plane)
      (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (set! (● r image) (Some p))
      (set! (● r width) (● f width))
      (set! (● r height) (● f height))
      (match (● r recording)
        ((Some out) (recorded (write-entry! out "frame" (serialize f))))
        ((None) (unit)))
      p)
    (define (render! (r (Renderer G)) (f Renderer-Frame))
      (→ Plane)
      (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((encoder (create-command-encoder (● r gpu))) (p (encode! r f encoder)))
        (submit (● r gpu) (list (finish (● r gpu) encoder)))
        (completed! r p f)))
    ;; The compositor for the surface's format, made with the first frame
    ;; presented; a replay presents none.
    (define (compositor! (r (Renderer G))) (→ Compositor) (! IO) (∀ (G)) (⊨ (Gpu G))
      (match (● r compositor)
        ((Some blit) blit)
        ((None) (let ((p (make-compositor (● r gpu) (● r format))))
                  (set! (● r compositor) (Some p))
                  p))))
    ;; A frame drawn and composed onto `surface` in one submission.
    (define (present-render! (r (Renderer G)) (f Renderer-Frame) (surface Image))
      (→ Unit) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((encoder (create-command-encoder (● r gpu))) (p (encode! r f encoder)))
        (present! (● r gpu) (compositor! r) encoder (● p view) surface)
        (submit (● r gpu) (list (finish (● r gpu) encoder)))
        (completed! r p f)
        (unit)))

    (define (renderer-forward (r (Renderer G))) (→ (Forward G)) (∀ (G)) (⊨ (Gpu G)) (● r forward))
    (define (renderer-output (r (Renderer G))) (→ Plane) (∀ (G)) (⊨ (Gpu G))
      (match (● r image) ((Some p) p) (_ (panic "renderer has no completed frame"))))
    (define (renderer-size (r (Renderer G))) (→ (Pair I32 I32)) (∀ (G)) (⊨ (Gpu G))
      (Pair (● r width) (● r height)))

    ;; ---- Replay ----

    ;; What a replay has made, by ID: the palettes, which meshes are made
    ;; with, and what disposes of each resource.
    (record Replaying
      ((palettes (Table (Handle Palette-Resource)))
       (disposals (Table (Fn → Unit ! IO Suspend)))))
    (define (kept! (state Replaying) (r (Renderer G)) (h (Handle T))) (→ Unit) (∀ (T G)) (⊨ (Gpu G))
      (set! (● state disposals)
            (table-set (● state disposals) (repr (handle-id h)) (lambda () (dispose! r h)))))
    (define (replayed! (r (Renderer G)) (state Replaying) (change Change))
      (→ Unit) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (match change
        ((Palette-Made id source)
         (let ((h (palette-of-source! r id source)))
           (set! (● state palettes) (table-set (● state palettes) (repr id) h))
           (kept! state r h)))
        ((Mesh-Made id name source owns)
         (kept! state r (mesh-of-source! r id name source
                                         (match (table-ref (● state palettes)
                                                           (repr (● source palette)))
                                           ((Some p) p)
                                           ((None)
                                            (panic "a recorded mesh names no recorded palette")))
                                         owns)))
        ((Lights-Made id name lights) (kept! state r (lights-of! r id name lights)))
        ((Directional-Made id name shadows) (kept! state r (directional-of! r id name shadows)))
        ((Sky-Made id name baked) (kept! state r (sky-of! r id name baked)))
        ((Dispose id)
         (match (table-ref (● state disposals) (repr id))
           ((Some dispose) (dispose))
           ((None) (panic "a recording disposes of what it never made"))))))
    ;; A recording's entries, up to `limit` of them, made and drawn again by
    ;; a renderer that has made nothing yet; how many were read.
    (define (replay! (r (Renderer G)) (in (Buffered-Reader P)) (limit (Option I64)))
      (→ I64)
      (! IO Suspend)
      (∀ (P G))
      (⊨ (Read-Port P) (Gpu G))
      (unless (= (● r next) 1)
        (panic "a recording is replayed by a renderer that has made nothing"))
      (let ((state (new Replaying (palettes (empty-table)) (disposals (empty-table)))))
        (read-entries! in limit
                       (lambda (e)
                         (cond
                          ((= (● e kind) "resource")
                           (replayed! r state (deserialize (● e bytes))))
                          ((= (● e kind) "frame")
                           (render! r (deserialize (● e bytes)))
                           (unit))
                          (else
                           (panic (string-append "unknown recording entry: " (● e kind)))))))))

    ;; ---- Recordings ----

    ;; A renderer's recording: a sequence of entries, each a kind and its
    ;; bytes: what a resource was made from, its disposal, or a frame. An
    ;; entry is a JSON header line naming its kind and size, then its bytes as
    ;; base64 lines of at most 24 KiB each, so a large mesh never becomes one
    ;; JSON string. A reader
    ;; stops right after the last entry it was asked for.

    (record Entry
      ((kind String)
       (bytes Bytes)))

    ;; Where a renderer records: any port, which a renderer keeps without
    ;; naming its type, as a function that writes to it.
    (record Recording
      ((write (Fn Bytes → (Result Unit Io-Error) ! IO Suspend))))

    (define (recording-to (port P)) (→ Recording)
      (∀ (P))
      (⊨ (Write-Port P))
      (new Recording (write (lambda (bytes) (write-all port bytes)))))

    (instance (Write-Port Recording)
      (define (write-all (port Recording) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO Suspend)
        ((● port write) bytes)))

    ;; Binary lines are bounded so a large mesh never becomes one JSON string.
    (define part-size (→ I64) 24576)
    (define (write-block! (out P) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (let loop ((at 0))
        (if (< at (array-length bytes))
            (let ((end (min (array-length bytes) (+ at part-size))))
              (result-let* ((_ (write-line out
                                           (string-append "\""
                                                          (base64-text (subarray bytes at end))
                                                          "\""))))
                (loop end)))
            (Ok (unit)))))
    (define (write-entry! (out P) (kind String) (bytes Bytes))
      (→ (Result Unit Io-Error))
      (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (result-let* ((_ (write-line out
                                   (json->string
                                    (Json-Object
                                     (list (Pair "v" (Json-Integer 2))
                                           (Pair "entry" (Json-String kind))
                                           (Pair "bytes" (Json-Integer (array-length bytes)))))))))
        (write-block! out bytes)))

    ;; A recording that cannot be read, or is not one, fails the program.
    (define (next-line (in (Buffered-Reader P))) (→ (Option String)) (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (match (read-line! in)
        ((Ok line) line)
        ((Err error) (panic (string-append "reading a recording: " (● error message))))))

    (define (read-part (in (Buffered-Reader P)) (n I64)) (→ Bytes) (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (match (next-line in)
        ((None) (panic "truncated recording block"))
        ((Some line)
         (let ((len (string-length line)))
           (unless (and (= len (+ 2 (* 4 (quotient (+ n 2) 3))))
                        (string-prefix? "\"" line) (string-suffix? "\"" line))
             (panic "invalid recording block line"))
           (let ((part (decode-base64 (substring line 1 (- len 1)))))
             (unless (= n (array-length part)) (panic "recording block size mismatch"))
             part)))))
    ;; Allocate the joined block only after every promised chunk has arrived.
    (define (read-block (in (Buffered-Reader P)) (size I64)) (→ Bytes) (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (unless (and (>= size 0) (<= size 2147483647)) (panic "invalid recording block size"))
      (if (<= size part-size) (if (= size 0) (array) (read-part in size))
          (let loop ((left size) (parts (ann (Nil) (List Bytes))))
            (if (= left 0)
                (let ((bytes (make-array size (i32->u8 0))))
                  (fold-left (lambda (end part) (let ((n (array-length part)))
                                                  (array-copy! bytes (- end n) part 0 n) (- end n)))
                             size
                             parts)
                  bytes)
                (let* ((n (min left part-size)) (part (read-part in n)))
                  (loop (- left n) (Cons part parts)))))))
    (define (member (json Json) (key String)) (→ Json)
      (match (json-member json key)
        ((Some v) v)
        ((None) (panic (string-append "a recording entry lacks " key)))))
    (define (read-entry (in (Buffered-Reader P)) (header String)) (→ Entry) (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (match (string->json header)
        ((Some object)
         (unless (match (member object "v") ((Json-Integer 2) #t) (_ #f))
           (panic "unsupported recording version"))
         (match (Pair (member object "entry") (member object "bytes"))
           ((Pair (Json-String kind) (Json-Integer size))
            (new Entry (kind kind) (bytes (read-block in size))))
           (_ (panic "invalid recording entry header"))))
        ((None) (panic "invalid recording entry header"))))
    ;; Each entry in turn, up to `limit` of them; how many were read.
    (define (read-entries! (in (Buffered-Reader P))
                           (limit (Option I64))
                           (each (Fn Entry → Unit ! IO Suspend)))
      (→ I64) (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (match limit ((Some n) (when (< n 0) (panic "negative recording limit"))) (_ (unit)))
      (let loop ((count 0))
        (if (match limit ((Some n) (= count n)) (_ #f))
            count
            (match (next-line in)
              ((None) count)
              ((Some header) (each (read-entry in header)) (loop (+ count 1)))))))

    ))
