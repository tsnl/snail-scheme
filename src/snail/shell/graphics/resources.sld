;; What a renderer draws with: palettes of materials and images, meshes,
;; sets of lights, directional lights and the shadow cascades of those that
;; cast them, and skies. A `ResourceManager` makes each on its device, whole,
;; and it never changes; the program that made it frees it, explicitly, with
;; `free!`, the one write a resource ever sees. A freed resource's handle is
;; a tombstone: every handle naming it is the same shared record, and any
;; later use of it fails, saying what was freed. Handles are never reused,
;; so a dangling one always finds its tombstone.
;;
;; A `ResourcePack` names the resources a renderer may draw, each kind in a
;; table by name. A renderer locks its manager for as long as it lives, and
;; nothing is freed while the manager is locked, so a renderer never meets a
;; tombstone after it is made. To draw another pack: make its resources,
;; release the old renderer, free what the new pack does not name, then make
;; the new renderer.
;;
;;   (let* ((box (gltf-mesh m gltf read (None)))
;;          (r (make-renderer m (resource-pack (list (entry "box" box)) ...) 1)))
;;     (render! r frame)
;;     (release-renderer! r)
;;     (free! m box))
(define-library (snail shell graphics resources)
  (export Handle
          handle-value
          free!
          ResourceManager
          make-resource-manager
          release-resource-manager!
          lock-manager!
          unlock-manager!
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
          ResourcePack
          resource-pack
          entry
          free-pack!
          pack-palettes
          PackSource
          pack-source
          Restored
          restore-pack
          free-restored!)
  (import
   (snail core base)
   (snail core io)
   (snail core table)
   (snail shell wire)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics gltf)
   (snail shell graphics forward scene)
   (only (snail shell graphics forward lights) Punctual)
   (only (snail shell graphics forward environment) Sky make-sky release-sky)
   (only (snail shell graphics forward render)
         ForwardDevice
         make-forward-device
         release-forward-device
         Cascades
         make-cascades
         release-cascades)
   (snail shell graphics compositor)
   (only (snail shell graphics scene) SceneNode scene-geometry))
  (begin

    ;; ---- Handles and tombstones ----

    ;; What a resource is on the device, or, once freed, its tombstone.
    (enum (State T)
      (Live ((value T)))
      (Freed))
    ;; A resource as every holder names it, one shared record: its ID, the
    ;; kind of thing it is, its state, and what lets its GPU objects go.
    (record (Handle T)
      ((id I64)
       (kind String)
       (state (State T))
       (free (Fn T → Unit))))
    ;; What a live resource is; a tombstone's use fails.
    (define (handle-value (r (Handle T))) (→ T) (∀ (T))
      (match (● r state)
        ((Live v) v)
        ((Freed) (panic (string-append (● r kind) " " (show (● r id)) " was freed, and is used")))))

    ;; ---- The manager ----

    ;; The device and what every renderer on it shares: the forward
    ;; pipelines, the geometry unpacker and the compositor; how many
    ;; resources live; whether a renderer holds it locked; and the port a
    ;; recording is written to, when one is, for which every resource keeps
    ;; what it was made from.
    (record ResourceManager
      ((gpu Gpu)
       (format TextureFormat)
       (device ForwardDevice)
       (unpacker Unpacker)
       (compositor (Option Compositor))
       (recording (Option OutputPort))
       (next I64)
       (live I64)
       (locked Bool)))
    (define (make-resource-manager (gpu Gpu) (recording (Option OutputPort))) (→ ResourceManager)
      (new ResourceManager
        (gpu gpu)
        (format (● ((● gpu request-device)) format))
        (device (make-forward-device gpu))
        (unpacker (make-unpacker gpu))
        (compositor (None))
        (recording recording)
        (next 1)
        (live 0)
        (locked #f)))
    (define (manager-recording (m ResourceManager)) (→ (Option OutputPort)) (● m recording))
    ;; The compositor for the surface's format, made with the first frame
    ;; presented; a replay presents none.
    (define (compositor! (m ResourceManager)) (→ Compositor)
      (match (● m compositor)
        ((Some blit) blit)
        ((None) (let ((p (make-compositor (● m gpu) (● m format))))
                  (set! (● m compositor) (Some p))
                  p))))
    ;; One renderer at a time holds its manager locked, from when it is
    ;; made until it is released.
    (define (lock-manager! (m ResourceManager)) (→ Unit)
      (when (● m locked) (panic "a resource manager draws with one renderer at a time"))
      (set! (● m locked) #t))
    (define (unlock-manager! (m ResourceManager)) (→ Unit)
      (set! (● m locked) #f))
    ;; Every resource must be freed, and its renderer released, before its
    ;; manager.
    (define (release-resource-manager! (m ResourceManager)) (→ Unit)
      (when (● m locked) (panic "a resource manager is released while a renderer holds it"))
      (unless (= (● m live) 0)
        (panic (string-append (show (● m live)) " renderer resources outlive their manager")))
      (release-forward-device (● m device))
      (release-unpacker (● m gpu) (● m unpacker))
      (match (● m compositor) ((Some p) (release-compositor (● m gpu) p)) ((None) (unit))))
    ;; A new resource, which its maker frees.
    (define (made! (m ResourceManager) (kind String) (value T) (free (Fn T → Unit)))
      (→ (Handle T))
      (∀ (T))
      (let ((id (● m next)))
        (set! (● m next) (+ id 1))
        (set! (● m live) (+ (● m live) 1))
        (new Handle (id id) (kind kind) (state (Live value)) (free free))))
    ;; The resource's GPU objects let go, and its handle a tombstone: the
    ;; one write a resource ever sees, which fails while a renderer holds
    ;; the manager.
    (define (free! (m ResourceManager) (r (Handle T))) (→ Unit) (∀ (T))
      (when (● m locked)
        (panic
         (string-append "a " (● r kind) " cannot be freed while a renderer holds its manager")))
      ((● r free) (handle-value r))
      (set! (● r state) (Freed))
      (set! (● m live) (- (● m live) 1)))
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
      (→ (Handle PaletteResource))
      (made! m "palette"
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
      (→ (Handle PaletteResource))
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
    ;; A mesh's geometry, the palette it draws with, and whether that palette
    ;; is its own, which it frees with itself.
    (record MeshResource
      ((model Model)
       (palette (Handle PaletteResource))
       (owns-palette Bool)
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
    (define (mesh-of-source (m ResourceManager)
                            (s MeshSource)
                            (palette (Handle PaletteResource))
                            (owns Bool))
      (→ (Handle MeshResource))
      (let* ((p (● (handle-value palette) palette))
             (model (upload-model (● m gpu) (● m unpacker) (source-gltf s (● p materials))
                                  (map (lambda (b) (● b bytes)) (● s buffers)) p (● s skin))))
        (made! m "mesh"
               (new MeshResource
                 (model model)
                 (palette palette)
                 (owns-palette owns)
                 (source (kept m s)))
               (lambda (mesh)
                 (release-model (● m gpu) (● mesh model))
                 (when (● mesh owns-palette) (free! m (● mesh palette)))))))
    ;; A mesh of a glTF's placements, drawn with `palette`, which its maker
    ;; frees after it, and its skin, whose joints follow each instance's
    ;; root.
    (define (make-mesh (m ResourceManager)
                       (g Gltf)
                       (read (Fn (List String) → (List Bytes)))
                       (palette (Handle PaletteResource))
                       (skin (Option SkinLayout)))
      (→ (Handle MeshResource))
      (mesh-of-source m (mesh-source g read palette skin) palette #f))
    (define (mesh-source (g Gltf)
                         (read (Fn (List String) → (List Bytes)))
                         (palette (Handle PaletteResource))
                         (skin (Option SkinLayout)))
      (→ MeshSource)
      (let ((buffers (model-buffers g (model-buffer-files g read))))
        (new MeshSource
          (size (● g size))
          (buffers (map (lambda (pair)
                          (new BufferBytes (start (● pair first start)) (bytes (● pair second))))
                        (zip (● g buffers) buffers)))
          (placed (● g placed))
          (skin skin)
          (palette (● palette id)))))
    ;; A mesh with a palette of its own glTF's materials, freed with it. An
    ;; authored
    ;; asset's blended primitives must be convex shells, which sorting each
    ;; one whole draws correctly.
    (define (gltf-mesh (m ResourceManager)
                       (g Gltf)
                       (read (Fn (List String) → (List Bytes)))
                       (skin (Option SkinLayout)))
      (→ (Handle MeshResource))
      (check-transparent-meshes g
                                (model-buffers g (model-buffer-files g read))
                                (drawable-materials g))
      (let ((palette (gltf-palette m g read (None))))
        (mesh-of-source m (mesh-source g read palette skin) palette #t)))
    ;; One mesh of every model a scene graph places, each placement baked in.
    (define (scene-mesh (m ResourceManager)
                        (read (Fn (List String) → (List Bytes)))
                        (node SceneNode))
      (→ (Handle MeshResource))
      (gltf-mesh m (drawable (scene-geometry node (lambda (path) (read-model-file read path)))) read
                 (None)))
    (define (mesh-bounds (mesh (Handle MeshResource))) (→ (Pair (List F64) (List F64)))
      (let ((model (● (handle-value mesh) model)))
        (new Pair (first (● model low)) (second (● model high)))))
    ;; A mesh's vertices and triangles.
    (define (mesh-counts (mesh (Handle MeshResource))) (→ (Pair I64 I64))
      (let ((model (● (handle-value mesh) model)))
        (new Pair
          (first (● model vertex-count))
          (second
           (quotient (fold-left (lambda (n d) (+ n (i32->i64 (● d count)))) 0 (● model draws))
                     3)))))

    ;; ---- Lights and skies ----

    ;; Fixtures, binned into the light grid once for as long as frames place
    ;; the same ones; or moving lights, such as a car's lamps, which one
    ;; transform places together and a frame writes again.
    (enum LightSet
      (Fixtures ((lights (List Punctual))))
      (Moving ((lights (List Punctual))))
      (deriving Serialize Deserialize))
    (define (make-light-set (m ResourceManager) (lights LightSet)) (→ (Handle LightSet))
      (made! m "light set" lights (lambda (_) (unit))))

    ;; A directional light, and the cascades of its shadows, `side` texels
    ;; square, when it casts them. A frame says where it points and how
    ;; bright it is.
    (record DirectionalLight
      ((cascades (Option Cascades))))
    (define (make-directional-light (m ResourceManager) (shadows (Option I32)))
      (→ (Handle DirectionalLight))
      (match shadows
        ((Some side)
         (unless (and (>= side 64) (<= side 8192)) (panic "invalid shadow cascade size")))
        ((None) (unit)))
      (made! m "directional light"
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
    (define (make-sky-resource (m ResourceManager) (bytes Bytes)) (→ (Handle Sky))
      (made! m "sky" (make-sky (● m gpu) bytes) (lambda (sky) (release-sky (● m gpu) sky))))

    ;; ---- Packs ----

    ;; The resources a renderer may draw, each kind by name.
    (record ResourcePack
      ((meshes (Table (Handle MeshResource)))
       (lights (Table (Handle LightSet)))
       (directional (Table (Handle DirectionalLight)))
       (skies (Table (Handle Sky)))))
    (define (entry (name String) (value T)) (→ (Pair String T)) (∀ (T))
      (new Pair (first name) (second value)))
    (define (named (entries (List (Pair String T)))) (→ (Table T)) (∀ (T))
      (fold-left (lambda (table e)
                   (when (table-contains? table (● e first))
                     (panic (string-append "a resource pack names " (● e first) " twice")))
                   (table-set table (● e first) (● e second)))
                 (empty-table)
                 entries))
    (define (resource-pack (meshes (List (Pair String (Handle MeshResource))))
                           (lights (List (Pair String (Handle LightSet))))
                           (directional (List (Pair String (Handle DirectionalLight))))
                           (skies (List (Pair String (Handle Sky)))))
      (→ ResourcePack)
      (new ResourcePack
        (meshes (named meshes))
        (lights (named lights))
        (directional (named directional))
        (skies (named skies))))
    ;; Each resource the pack names, once.
    (define (each-resource (pack ResourcePack)
                           (mesh (Fn (Handle MeshResource) → Unit))
                           (lights (Fn (Handle LightSet) → Unit))
                           (directional (Fn (Handle DirectionalLight) → Unit))
                           (sky (Fn (Handle Sky) → Unit)))
      (→ Unit)
      (for-each mesh (table-values (● pack meshes)))
      (for-each lights (table-values (● pack lights)))
      (for-each directional (table-values (● pack directional)))
      (for-each sky (table-values (● pack skies))))
    ;; Every resource the pack names freed, as a program that made them all
    ;; for one pack does when it is done with it.
    (define (free-pack! (m ResourceManager) (pack ResourcePack)) (→ Unit)
      (each-resource pack
                     (lambda (r) (free! m r)) (lambda (r) (free! m r))
                     (lambda (r) (free! m r)) (lambda (r) (free! m r))))
    ;; The palettes the pack's meshes draw with, each once, in the order
    ;; they were made.
    (define (pack-palettes (pack ResourcePack)) (→ (List (Handle PaletteResource)))
      (list-sort (lambda (a b) (< (● a id) (● b id)))
                 (fold-left (lambda (seen mesh)
                              (let ((p (● (handle-value mesh) palette)))
                                (if (any? (lambda (q) (= (● q id) (● p id))) seen)
                                    seen
                                    (Cons p seen))))
                            (Nil)
                            (table-values (● pack meshes)))))

    ;; ---- Sources ----

    ;; A pack as what its resources were made from, which a recording holds
    ;; and `restore-pack` makes again on any device.
    (record (Named T)
      ((name String)
       (value T))
      (deriving Serialize Deserialize))
    (record (Numbered T)
      ((id I64)
       (value T))
      (deriving Serialize Deserialize))
    (record PackSource
      ((palettes (List (Numbered PaletteSource)))
       (meshes (List (Named MeshSource)))
       (lights (List (Named LightSet)))
       (directional (List (Named (Option I32))))
       (skies (List (Named Bytes))))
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
    (define (pack-source (m ResourceManager) (pack ResourcePack)) (→ PackSource)
      (new PackSource
        (palettes
         (map
          (lambda (p) (new Numbered (id (● p id)) (value (source-of (● (handle-value p) source)))))
          (pack-palettes pack)))
        (meshes
         (each-named (● pack meshes) (lambda (mesh) (source-of (● (handle-value mesh) source)))))
        (lights (each-named (● pack lights) handle-value))
        (directional
         (each-named (● pack directional) (lambda (l) (light-shadows (handle-value l)))))
        (skies (each-named (● pack skies) (lambda (sky) (● (handle-value sky) baked))))))
    ;; A pack made again from its source, and the palettes its meshes draw
    ;; with, which `free-restored!` frees with the pack.
    (record Restored
      ((pack ResourcePack)
       (palettes (List (Handle PaletteResource)))))
    (define (free-restored! (m ResourceManager) (r Restored)) (→ Unit)
      (free-pack! m (● r pack))
      (for-each (lambda (p) (free! m p)) (● r palettes)))
    (define (restore-pack (m ResourceManager) (source PackSource)) (→ Restored)
      (let* ((palettes (map (lambda (p)
                              (new Pair
                                (first (● p id))
                                (second (make-palette-resource m (● p value)))))
                            (● source palettes)))
             (palette-of (lambda ((id I64)) (→ (Handle PaletteResource))
                           (match (find (lambda (p) (= (● p first) id)) palettes)
                             ((Some p) (● p second))
                             ((None) (panic "a recorded mesh names no recorded palette")))))
             (pack (resource-pack
                    (map (lambda (e)
                           (entry (● e name)
                                  (mesh-of-source m
                                                  (● e value)
                                                  (palette-of (● e value palette))
                                                  #f)))
                         (● source meshes))
                    (map (lambda (e) (entry (● e name) (make-light-set m (● e value))))
                         (● source lights))
                    (map (lambda (e) (entry (● e name) (make-directional-light m (● e value))))
                         (● source directional))
                    (map (lambda (e) (entry (● e name) (make-sky-resource m (● e value))))
                         (● source skies)))))
        (new Restored (pack pack) (palettes (map (lambda (p) (● p second)) palettes)))))))
