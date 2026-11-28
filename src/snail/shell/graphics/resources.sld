;; What a renderer draws with, made once and counted explicitly: palettes
;; of materials and images, meshes, sets of lights, directional lights and
;; the shadow cascades of those that cast them, skies, and ground fields.
;; A `ResourceManager` makes each on its device, held once by its maker;
;; whoever keeps one retains it, and lets it go with `release!`. The last
;; release frees its GPU objects. A mesh retains its palette.
;;
;; A `ResourcePack` names the resources a renderer may draw, each kind in a
;; table by name. A renderer retains everything its pack names for as long
;; as it lives, so replacing a renderer with one of a new pack keeps what
;; both name: make the new pack's renderer, then release the old.
;;
;;   (let* ((box (gltf-mesh m gltf read (None)))
;;          (r (make-renderer m (resource-pack (list (entry "box" box)) ...) 1)))
;;     (release! box)                                ; the renderer holds it now
;;     (render! r frame))
;;
;; These counts are of GPU objects, the one kind of value the collector
;; cannot free; every other value is shared and collected as usual.
(define-library (snail shell graphics resources)
  (export Counted
          counted-value
          retain!
          release!
          ResourceManager
          make-resource-manager
          release-resource-manager!
          manager-recording
          compositor!
          PaletteResource
          PaletteSource
          make-palette-resource
          gltf-palette
          MeshResource
          make-mesh
          gltf-mesh
          scene-mesh
          mesh-bounds
          mesh-counts
          LightSet
          Fixtures
          Moving
          make-light-set
          DirectionalLight
          make-directional-light
          Sky
          make-sky-resource
          GroundField
          make-field
          field-plane
          ResourcePack
          resource-pack
          entry
          retain-pack!
          release-pack!
          pack-palettes
          PackSource
          pack-source
          restore-pack)
  (import
   (snail core base)
   (snail core io)
   (snail core table)
   (snail shell wire)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics gltf)
   (only (snail shell graphics raster) Plane make-plane release-plane)
   (only (snail shell graphics still) read-plane)
   (snail shell graphics forward scene)
   (only (snail shell graphics forward lights) Punctual)
   (only (snail shell graphics forward environment) Sky make-sky release-sky)
   (only (snail shell graphics forward render)
         ForwardDevice
         make-forward-device
         release-forward-device
         Cascades
         make-cascades
         release-cascades
         Ground)
   (snail shell graphics compositor)
   (only (snail shell graphics scene) SceneNode scene-geometry))
  (begin

    ;; ---- Counting ----

    ;; A resource and how many hold it: its maker, each renderer whose pack
    ;; names it, each mesh that draws with it. `free` lets its GPU objects
    ;; go when the last holder releases it.
    (record (Counted T)
      ((id I64)
       (value T)
       (holders I64)
       (free (Fn T → Unit))))
    (define (counted-value (c (Counted T))) (→ T) (∀ (T)) (● c value))
    (define (retain! (c (Counted T))) (→ (Counted T)) (∀ (T))
      (when (<= (● c holders) 0) (panic "a released resource cannot be retained"))
      (set! (● c holders) (+ (● c holders) 1))
      c)
    (define (release! (c (Counted T))) (→ Unit) (∀ (T))
      (when (<= (● c holders) 0) (panic "a resource is released more often than it was held"))
      (set! (● c holders) (- (● c holders) 1))
      (when (= (● c holders) 0) ((● c free) (● c value))))

    ;; ---- The manager ----

    ;; The device and what every renderer on it shares: the forward
    ;; pipelines, the geometry unpacker and the compositor; how many
    ;; resources live; and the port a recording is written to, when one is,
    ;; for which every resource keeps what it was made from.
    (record ResourceManager
      ((gpu Gpu)
       (format TextureFormat)
       (device ForwardDevice)
       (unpacker Unpacker)
       (compositor (Option Compositor))
       (recording (Option OutputPort))
       (next I64)
       (live I64)))
    (define (make-resource-manager (gpu Gpu) (recording (Option OutputPort))) (→ ResourceManager)
      (new ResourceManager
        (gpu gpu)
        (format (● ((● gpu request-device)) format))
        (device (make-forward-device gpu))
        (unpacker (make-unpacker gpu))
        (compositor (None))
        (recording recording)
        (next 1)
        (live 0)))
    (define (manager-recording (m ResourceManager)) (→ (Option OutputPort)) (● m recording))
    ;; The compositor for the surface's format, made with the first frame
    ;; presented; a replay presents none.
    (define (compositor! (m ResourceManager)) (→ Compositor)
      (match (● m compositor)
        ((Some blit) blit)
        ((None) (let ((p (make-compositor (● m gpu) (● m format))))
                  (set! (● m compositor) (Some p))
                  p))))
    ;; Every resource must be let go before its manager.
    (define (release-resource-manager! (m ResourceManager)) (→ Unit)
      (unless (= (● m live) 0)
        (panic (string-append (show (● m live)) " renderer resources outlive their manager")))
      (release-forward-device (● m device))
      (release-unpacker (● m gpu) (● m unpacker))
      (match (● m compositor) ((Some p) (release-compositor (● m gpu) p)) ((None) (unit))))
    ;; A new resource, held by its maker.
    (define (counted! (m ResourceManager) (value T) (free (Fn T → Unit))) (→ (Counted T)) (∀ (T))
      (let ((id (● m next)))
        (set! (● m next) (+ id 1))
        (set! (● m live) (+ (● m live) 1))
        (new Counted
          (id id)
          (value value)
          (holders 1)
          (free (lambda (v) (free v) (set! (● m live) (- (● m live) 1)))))))
    (define (kept (m ResourceManager) (source T)) (→ (Option T)) (∀ (T))
      (match (● m recording) ((Some _) (Some source)) ((None) (None))))

    ;; ---- Palettes and meshes ----

    ;; What a palette was made from: its materials, its images' bytes and
    ;; its frames.
    (record PaletteSource
      ((materials (List Material))
       (images (List Bytes))
       (frames (List (List MaterialFrame))))
      (deriving Serialize Deserialize))
    (record PaletteResource
      ((palette Palette)
       (source (Option PaletteSource))))
    (define (make-palette-resource (m ResourceManager) (source PaletteSource))
      (→ (Counted PaletteResource))
      (counted! m
                (new PaletteResource
                  (palette (make-palette (● m gpu)
                                         (● source materials)
                                         (● source images)
                                         (● source frames)))
                  (source (kept m source)))
                (lambda (p) (release-palette (● m gpu) (● p palette)))))
    ;; A glTF's materials and images, with `frames`, or one that changes
    ;; nothing for each material.
    (define (gltf-palette (m ResourceManager)
                          (g Gltf)
                          (read (Fn (List String) → (List Bytes)))
                          (frames (Option (List (List MaterialFrame)))))
      (→ (Counted PaletteResource))
      (let* ((files (model-files g read)) (materials (drawable-materials g)))
        (make-palette-resource m (new PaletteSource
                                   (materials materials)
                                   (images (gltf-images g files (model-buffers g files)))
                                   (frames (match frames
                                             ((Some f) f)
                                             ((None) (default-frames materials))))))))

    ;; What a mesh was made from: its buffers, where each starts, its
    ;; placements, its skin, and its palette's ID.
    (record BufferBytes
      ((start I64)
       (bytes Bytes))
      (deriving Serialize Deserialize))
    (record MeshSource
      ((size I64)
       (buffers (List BufferBytes))
       (placed (List Placed))
       (skin (Option SkinLayout))
       (palette I64))
      (deriving Serialize Deserialize))
    ;; A mesh's geometry and the palette it draws with.
    (record MeshResource
      ((model Model)
       (palette (Counted PaletteResource))
       (source (Option MeshSource))))
    (define (source-gltf (s MeshSource) (materials (List Material))) (→ Gltf)
      (new Gltf
        (buffers (map (lambda (b) (new Buffer (source (DataSource (● b bytes))) (start (● b start))
                                       (length (array-length (● b bytes)))))
                      (● s buffers)))
        (size (● s size))
        (images (Nil))
        (materials materials)
        (placed (● s placed))))
    (define (mesh-of-source (m ResourceManager) (s MeshSource) (palette (Counted PaletteResource)))
      (→ (Counted MeshResource))
      (let* ((p (● palette value palette))
             (model (upload-model (● m gpu) (● m unpacker) (source-gltf s (● p materials))
                                  (map (lambda (b) (● b bytes)) (● s buffers)) p (● s skin))))
        (counted! m
                  (new MeshResource (model model) (palette (retain! palette)) (source (kept m s)))
                  (lambda (mesh)
                    (release-model (● m gpu) (● mesh model))
                    (release! (● mesh palette))))))
    ;; A mesh of a glTF's placements, drawn with `palette`, and its skin,
    ;; whose joints follow each instance's root.
    (define (make-mesh (m ResourceManager)
                       (g Gltf)
                       (read (Fn (List String) → (List Bytes)))
                       (palette (Counted PaletteResource))
                       (skin (Option SkinLayout)))
      (→ (Counted MeshResource))
      (let ((buffers (model-buffers g (model-buffer-files g read))))
        (mesh-of-source m
                        (new MeshSource
                          (size (● g size))
                          (buffers (map (lambda (pair) (new BufferBytes (start (● pair first start))
                                                            (bytes (● pair second))))
                                        (zip (● g buffers) buffers)))
                          (placed (● g placed))
                          (skin skin)
                          (palette (● palette id)))
                        palette)))
    ;; A mesh with a palette of its own glTF's materials. An authored
    ;; asset's blended primitives must be convex shells, which sorting each
    ;; one whole draws correctly.
    (define (gltf-mesh (m ResourceManager)
                       (g Gltf)
                       (read (Fn (List String) → (List Bytes)))
                       (skin (Option SkinLayout)))
      (→ (Counted MeshResource))
      (check-transparent-meshes g
                                (model-buffers g (model-buffer-files g read))
                                (drawable-materials g))
      (let* ((palette (gltf-palette m g read (None))) (mesh (make-mesh m g read palette skin)))
        (release! palette)
        mesh))
    ;; One mesh of every model a scene graph places, each placement baked in.
    (define (scene-mesh (m ResourceManager)
                        (read (Fn (List String) → (List Bytes)))
                        (node SceneNode))
      (→ (Counted MeshResource))
      (gltf-mesh m (drawable (scene-geometry node (lambda (path) (read-model-file read path)))) read
                 (None)))
    (define (mesh-bounds (mesh (Counted MeshResource))) (→ (Pair (List F64) (List F64)))
      (new Pair (first (● mesh value model low)) (second (● mesh value model high))))
    ;; A mesh's vertices and triangles.
    (define (mesh-counts (mesh (Counted MeshResource))) (→ (Pair I64 I64))
      (let ((model (● mesh value model)))
        (new Pair
          (first (● model vertex-count))
          (second
           (quotient (fold-left (lambda (n d) (+ n (i32->i64 (● d count)))) 0 (● model draws))
                     3)))))

    ;; ---- Lights, skies and ground fields ----

    ;; Fixtures, binned into the light grid once for as long as frames place
    ;; the same ones; or moving lights, such as a car's lamps, which one
    ;; transform places together and a frame writes again.
    (enum LightSet
      (Fixtures ((lights (List Punctual))))
      (Moving ((lights (List Punctual))))
      (deriving Serialize Deserialize))
    (define (make-light-set (m ResourceManager) (lights LightSet)) (→ (Counted LightSet))
      (counted! m lights (lambda (_) (unit))))

    ;; A directional light, and the cascades of its shadows, `side` texels
    ;; square, when it casts them. A frame says where it points and how
    ;; bright it is.
    (record DirectionalLight
      ((cascades (Option Cascades))))
    (define (make-directional-light (m ResourceManager) (shadows (Option I32)))
      (→ (Counted DirectionalLight))
      (match shadows
        ((Some side)
         (unless (and (>= side 64) (<= side 8192)) (panic "invalid shadow cascade size")))
        ((None) (unit)))
      (counted! m
                (new DirectionalLight (cascades (match shadows
                                                  ((Some side)
                                                   (Some (make-cascades (● m gpu) side)))
                                                  ((None) (None)))))
                (lambda (l)
                  (match (● l cascades)
                    ((Some c) (release-cascades (● m gpu) c))
                    ((None) (unit))))))
    (define (light-shadows (l DirectionalLight)) (→ (Option I32))
      (match (● l cascades) ((Some c) (Some (● c side))) ((None) (None))))

    ;; A sky from its baked bytes, which it keeps.
    (define (make-sky-resource (m ResourceManager) (bytes Bytes)) (→ (Counted Sky))
      (counted! m (make-sky (● m gpu) bytes) (lambda (sky) (release-sky (● m gpu) sky))))

    ;; A ground field of `width` by `height` texels the ground materials
    ;; read where `frame` places it. RG encodes signed X/Z normal detail, B
    ;; standing water, A compacted or damp soil; a zero texel is untouched
    ;; ground. A program paints it (`field-plane`).
    (record GroundField
      ((ground Ground)
       (width I32)
       (height I32)
       (frame Vec4f)))
    (define (make-field (m ResourceManager) (width I32) (height I32) (frame Vec4f))
      (→ (Counted GroundField))
      (let* ((gpu (● m gpu))
             (plane (make-plane gpu "scene/ground-field" width height (Rgba8Unorm)
                                (list (TextureBinding)
                                      (StorageBinding)
                                      (TextureCopySrc)
                                      (TextureCopyDst))))
             (b ((● gpu create-buffer) (new BufferDescriptor (label "scene/ground-frame") (size 16)
                                            (usage (list (Uniform) (CopyDst)))))))
        ((● gpu write-buffer) b 0 (pod-bytes (ann (shape) (Shape Vec4f)) frame))
        (counted! m
                  (new GroundField
                    (ground (new Ground (plane plane) (frame b)))
                    (width width)
                    (height height)
                    (frame frame))
                  (lambda (f) (release-plane gpu (● f ground plane))
                          ((● gpu destroy) (BufferObject (● f ground frame)))))))
    (define (field-plane (f (Counted GroundField))) (→ Plane) (● f value ground plane))

    ;; ---- Packs ----

    ;; The resources a renderer may draw, each kind by name.
    (record ResourcePack
      ((meshes (Table (Counted MeshResource)))
       (lights (Table (Counted LightSet)))
       (directional (Table (Counted DirectionalLight)))
       (skies (Table (Counted Sky)))
       (fields (Table (Counted GroundField)))))
    (define (entry (name String) (value T)) (→ (Pair String T)) (∀ (T))
      (new Pair (first name) (second value)))
    (define (named (entries (List (Pair String T)))) (→ (Table T)) (∀ (T))
      (fold-left (lambda (table e)
                   (when (table-contains? table (● e first))
                     (panic (string-append "a resource pack names " (● e first) " twice")))
                   (table-set table (● e first) (● e second)))
                 (empty-table)
                 entries))
    (define (resource-pack (meshes (List (Pair String (Counted MeshResource))))
                           (lights (List (Pair String (Counted LightSet))))
                           (directional (List (Pair String (Counted DirectionalLight))))
                           (skies (List (Pair String (Counted Sky))))
                           (fields (List (Pair String (Counted GroundField)))))
      (→ ResourcePack)
      (new ResourcePack
        (meshes (named meshes))
        (lights (named lights))
        (directional (named directional))
        (skies (named skies))
        (fields (named fields))))
    ;; Each resource the pack names, retained or released once.
    (define (each-resource (pack ResourcePack)
                           (mesh (Fn (Counted MeshResource) → Unit))
                           (lights (Fn (Counted LightSet) → Unit))
                           (directional (Fn (Counted DirectionalLight) → Unit))
                           (sky (Fn (Counted Sky) → Unit))
                           (field (Fn (Counted GroundField) → Unit)))
      (→ Unit)
      (for-each mesh (table-values (● pack meshes)))
      (for-each lights (table-values (● pack lights)))
      (for-each directional (table-values (● pack directional)))
      (for-each sky (table-values (● pack skies)))
      (for-each field (table-values (● pack fields))))
    (define (retain-pack! (pack ResourcePack)) (→ Unit)
      (each-resource pack
                     (lambda (r) (retain! r) (unit)) (lambda (r) (retain! r) (unit))
                     (lambda (r) (retain! r) (unit)) (lambda (r) (retain! r) (unit))
                     (lambda (r) (retain! r) (unit))))
    (define (release-pack! (pack ResourcePack)) (→ Unit)
      (each-resource pack release! release! release! release! release!))
    ;; The palettes the pack's meshes draw with, each once, in the order
    ;; they were made.
    (define (pack-palettes (pack ResourcePack)) (→ (List (Counted PaletteResource)))
      (list-sort (lambda (a b) (< (● a id) (● b id)))
                 (fold-left (lambda (seen mesh)
                              (let ((p (● mesh value palette)))
                                (if (any? (lambda (q) (= (● q id) (● p id))) seen)
                                    seen
                                    (Cons p seen))))
                            (Nil)
                            (table-values (● pack meshes)))))

    ;; ---- Sources ----

    ;; A pack as what its resources were made from, which a recording holds
    ;; and `restore-pack` makes again on any device. A field holds its
    ;; texels as they are when the source is taken.
    (record (Named T)
      ((name String)
       (value T))
      (deriving Serialize Deserialize))
    (record (Numbered T)
      ((id I64)
       (value T))
      (deriving Serialize Deserialize))
    (record FieldSource
      ((width I32)
       (height I32)
       (frame Vec4f)
       (texels Bytes))
      (deriving Serialize Deserialize))
    (record PackSource
      ((palettes (List (Numbered PaletteSource)))
       (meshes (List (Named MeshSource)))
       (lights (List (Named LightSet)))
       (directional (List (Named (Option I32))))
       (skies (List (Named Bytes)))
       (fields (List (Named FieldSource))))
      (deriving Serialize Deserialize))
    (define (source-of (source (Option T))) (→ T) (∀ (T))
      (match source
        ((Some s) s)
        ((None) (panic "a resource made without its source cannot be recorded"))))
    (define (each-named (table (Table T)) (f (Fn T → U))) (→ (List (Named U))) (∀ (T U))
      (map (lambda (name) (new Named (name name) (value (f (match (table-ref table name)
                                                             ((Some v) v)
                                                             ((None) (panic "unreachable")))))))
           (list-sort string<? (table-keys table))))
    (define (field-source (m ResourceManager) (f GroundField)) (→ FieldSource)
      (new FieldSource (width (● f width)) (height (● f height)) (frame (● f frame))
           (texels (read-plane (● m gpu) (● f ground plane) (● f width) (● f height) 4))))
    (define (pack-source (m ResourceManager) (pack ResourcePack)) (→ PackSource)
      (new PackSource
        (palettes
         (map (lambda (p) (new Numbered (id (● p id)) (value (source-of (● p value source)))))
              (pack-palettes pack)))
        (meshes (each-named (● pack meshes) (lambda (mesh) (source-of (● mesh value source)))))
        (lights (each-named (● pack lights) (lambda (l) (● l value))))
        (directional (each-named (● pack directional) (lambda (l) (light-shadows (● l value)))))
        (skies (each-named (● pack skies) (lambda (sky) (● sky value baked))))
        (fields (each-named (● pack fields) (lambda (f) (field-source m (● f value)))))))
    ;; The pack a source describes, each resource made again and held by
    ;; the pack's maker, who releases it with `release-pack!`.
    (define (restore-pack (m ResourceManager) (source PackSource)) (→ ResourcePack)
      (let* ((palettes (map (lambda (p)
                              (new Pair
                                (first (● p id))
                                (second (make-palette-resource m (● p value)))))
                            (● source palettes)))
             (palette-of (lambda ((id I64)) (→ (Counted PaletteResource))
                           (match (find (lambda (p) (= (● p first) id)) palettes)
                             ((Some p) (● p second))
                             ((None) (panic "a recorded mesh names no recorded palette")))))
             (pack (resource-pack
                    (map (lambda (e)
                           (entry (● e name)
                                  (mesh-of-source m (● e value) (palette-of (● e value palette)))))
                         (● source meshes))
                    (map (lambda (e) (entry (● e name) (make-light-set m (● e value))))
                         (● source lights))
                    (map (lambda (e) (entry (● e name) (make-directional-light m (● e value))))
                         (● source directional))
                    (map (lambda (e) (entry (● e name) (make-sky-resource m (● e value))))
                         (● source skies))
                    (map (lambda (e) (entry (● e name) (restored-field m (● e value))))
                         (● source fields)))))
        (for-each (lambda (p) (release! (● p second))) palettes)
        pack))
    (define (restored-field (m ResourceManager) (s FieldSource)) (→ (Counted GroundField))
      (let ((f (make-field m (● s width) (● s height) (● s frame))))
        ((● m gpu write-texture) (whole-texture (● f value ground plane texture)) (* 4 (● s width))
         (● s width) (● s height) (● s texels))
        f))))
