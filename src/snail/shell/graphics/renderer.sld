;; A renderer draws one `RendererFrame` at a time with the resources of one
;; `ResourcePack` ((snail shell graphics resources)), which it is made with
;; and keeps unchanged until it is released. It holds its manager locked for
;; as long as it lives, so nothing it draws is freed under it. A frame is plain data naming
;; them: the meshes drawn, each instance's bones and material frame, the
;; lights placed and the sky. To draw with other
;; resources, make a renderer of their pack and release this one.
;;
;; All the state of drawing is here: the targets, the buffers of bones,
;; frames and records, the materials bound, the light grid. A renderer
;; lays out its pack's material frames and skins once, when it is made.
;;
;; When its manager records, a renderer writes its pack's sources when it
;; is made and each frame it draws (`(snail shell graphics recording)`);
;; `replay` draws such a recording again on any device.
(define-library (snail shell graphics renderer)
  (export Renderer
          make-renderer
          release-renderer!
          RendererFrame
          RendererFrame-shining-set
          RendererFrame-lights-set
          RendererFrame-shading-set
          RendererFrame-cascade-set
          renderer-frame
          Draw
          PlacedLights
          Shining
          render!
          present-render!
          Replayed
          release-replayed!
          renderer-output
          renderer-size
          renderer-forward
          replay)
  (import
   (snail core base)
   (snail core io)
   (snail core table)
   (snail shell wire)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics recording)
   (only (snail shell graphics animation) product-column v4)
   (only (snail shell game rigid-body) V3 v3)
   (only (snail shell graphics raster) Camera3D Plane release-plane)
   (only (snail shell graphics passes) Tone Neutral Photographic Filmic)
   (snail shell graphics forward scene)
   (only (snail shell graphics forward lights) Punctual LightGrid light-grid update-moving-lights!)
   (only (snail shell graphics forward environment) Sky)
   (snail shell graphics forward render)
   (snail shell graphics compositor)
   (snail shell graphics resources))
  (begin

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
    (record PlacedLights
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
    (record RendererFrame
      ((camera Camera3D)
       (width I32)
       (height I32)
       (samples I32)
       (exposure F32)
       (tone Tone)
       (sky String)
       (shining (List Shining))
       (shading Shading)
       (cascade I32)
       (lights (List PlacedLights))
       (draws (List Draw)))
      (deriving Serialize Deserialize))
    ;; A frame of no directional lights and no lights.
    (define (renderer-frame (camera Camera3D)
                            (w I32)
                            (h I32)
                            (samples I32)
                            (exposure F32)
                            (tone Tone)
                            (sky String) (draws (List Draw)))
      (→ RendererFrame)
      (new RendererFrame
        (camera camera) (width w) (height h) (samples samples) (exposure exposure) (tone tone)
        (sky sky) (shining (Nil)) (shading (MetallicRoughness)) (cascade -1) (lights (Nil))
        (draws draws)))

    ;; ---- Renderers ----

    ;; The light grid binned for a frame's fixtures, which it keeps for as
    ;; long as frames place the same ones.
    (record Grid
      ((key Bytes)
       (grid LightGrid)
       (capacity I64)))
    ;; A mesh as the renderer resolved its name, once, to slots in its
    ;; tables: its geometry; its materials bound, each with the start of
    ;; its frames' span in the frame table; how many frames each material
    ;; has at least; its bones per instance; the start of its skin's span
    ;; in the influences, or -1; and how many of its vertices come before
    ;; the skinned ones. A frame's draw looks its name up once; the GPU
    ;; reads only these numbers.
    (record MeshSlot
      ((model Model)
       (bound (Array BoundMaterial))
       (frames I64)
       (bones I64)
       (influence I64)
       (prefix I64)))
    ;; The manager and the pack; the forward context; each mesh's slots, by
    ;; name, and every palette's bound materials; each light set, each
    ;; directional light's cascades and each sky, by name; the light grid;
    ;; and the last frame's image and size.
    (record Renderer
      ((manager ResourceManager)
       (pack ResourcePack)
       (forward Forward)
       (tone Tone)
       (meshes (Table MeshSlot))
       (bound (List (Array BoundMaterial)))
       (lights (Table LightSet))
       (directional (Table (Option Cascades)))
       (skies (Table Sky))
       (grid (Option Grid))
       (image (Option Plane))
       (width I32)
       (height I32)))

    ;; Each palette's frames end to end, each material's after the one
    ;; before; a material's first frame is its base.
    (define (frame-layout (palettes (List (Handle PaletteResource)))) (→ (List (List I64)))
      (reverse
       (● (fold-left (lambda (acc p)
                       (let ((tables (● (handle-value p) palette frames)))
                         (new Pair
                           (first (+ (● acc first) (length (concatenate tables))))
                           (second (Cons (reverse (● (fold-left (lambda (b t)
                                                                  (new Pair
                                                                    (first
                                                                     (+ (● b first) (length t)))
                                                                    (second (Cons (● b first)
                                                                                  (● b second)))))
                                                                (new Pair
                                                                  (first (● acc first))
                                                                  (second (Nil)))
                                                                tables)
                                                     second))
                                         (● acc second))))))
                     (new Pair (first 0) (second (Nil)))
                     palettes)
          second)))
    ;; Every palette's frames written as the frame table, and its materials
    ;; bound with their spans' starts; each palette's bound materials, by
    ;; palette.
    (define (bind-palettes (r Renderer)) (→ (List (Pair I64 (Array BoundMaterial))))
      (let* ((palettes (pack-palettes (● r pack))) (bases (frame-layout palettes)))
        (write-frames! (● r forward)
                       (pack frame-shape
                             (concatenate
                              (map (lambda (p) (concatenate (● (handle-value p) palette frames)))
                                   palettes))))
        (map (lambda (pair)
               (new Pair
                 (first (● pair first id))
                 (second (bind-palette (● r manager device)
                                       (● (handle-value (● pair first)) palette)
                                       (● pair second)))))
             (zip palettes bases))))
    ;; Every skinned mesh's influences written end to end, in name order;
    ;; where each one's span starts, by name.
    (define (lay-out-skins (r Renderer)) (→ (Table I64))
      (let loop ((names (list-sort string<? (table-keys (● r pack meshes)))) (at 0) (all (Nil))
                 (starts (empty-table)))
        (match names
          ((Nil) (write-influences! (● r forward) (array-concatenate (reverse all))) starts)
          ((Cons name rest)
           (match (● (handle-value (pack-mesh r name)) model skin)
             ((Some skin)
              (loop rest
                    (+ at (● skin vertices))
                    (Cons (● skin bytes) all)
                    (table-set starts name at)))
             ((None) (loop rest at all starts)))))))
    (define (mesh-slot (mesh MeshResource)
                       (bound (List (Pair I64 (Array BoundMaterial))))
                       (influence I64))
      (→ MeshSlot)
      (let ((model (● mesh model)) (palette (● mesh palette)))
        (new MeshSlot
          (model model)
          (bound (match (find (lambda (b) (= (● b first) (● palette id))) bound)
                   ((Some b) (● b second))
                   ((None) (panic "a mesh's palette is not in its renderer"))))
          (frames (fold-left (lambda (low table) (min low (length table))) 9223372036854775807
                             (● (handle-value palette) palette frames)))
          (bones (+ 1 (match (● model skin) ((Some s) (● s joints)) ((None) 0))))
          (influence influence)
          (prefix (- (● model vertex-count)
                     (match (● model skin) ((Some s) (● s vertices)) ((None) 0)))))))
    ;; Each mesh's name resolved to its slots.
    (define (resolve-meshes! (r Renderer)) (→ Unit)
      (let ((bound (bind-palettes r)) (starts (lay-out-skins r)))
        (set! (● r bound) (map (lambda (b) (● b second)) bound))
        (set! (● r meshes)
              (fold-left (lambda (table name)
                           (table-set table name (mesh-slot (handle-value (pack-mesh r name)) bound
                                                            (match (table-ref starts name)
                                                              ((Some at) at)
                                                              ((None) -1)))))
                         (empty-table)
                         (table-keys (● r pack meshes))))))

    ;; A table's resources as they are, each name's once.
    (define (values-of (table (Table (Handle T)))) (→ (Table T)) (∀ (T))
      (fold-left
       (lambda (out name) (table-set out name (handle-value (found table name "resource"))))
       (empty-table)
       (table-keys table)))
    ;; A renderer of `pack`, drawing with `in-flight` frames at once; only
    ;; one is supported yet. It locks the manager until it is released, and
    ;; resolves every name its pack holds now, so a freed resource in the
    ;; pack fails here, not in a frame.
    (define (make-renderer (m ResourceManager) (pack ResourcePack) (in-flight I64)) (→ Renderer)
      (unless (= in-flight 1) (panic "a renderer draws one frame in flight"))
      (lock-manager! m)
      (let ((r (new Renderer
                 (manager m)
                 (pack pack)
                 (forward (make-forward (● m device) (Photographic)))
                 (tone (Photographic))
                 (meshes (empty-table))
                 (bound (Nil))
                 (lights (values-of (● pack lights)))
                 (directional (fold-left (lambda (out name)
                                           (table-set out
                                                      name
                                                      (● (handle-value
                                                          (found (● pack directional) name "light"))
                                                         cascades)))
                                         (empty-table)
                                         (table-keys (● pack directional))))
                 (skies (values-of (● pack skies)))
                 (grid (None))
                 (image (None)) (width 0) (height 0))))
        (resolve-meshes! r)
        (match (manager-recording m)
          ((Some out) (write-entry! out "pack" (serialize (pack-source m pack))))
          ((None) (unit)))
        r))
    (define (release-renderer! (r Renderer)) (→ Unit)
      (let ((gpu (● r manager gpu)))
        (for-each (lambda (b) (release-materials gpu b)) (● r bound))
        (match (● r grid) ((Some g) (release-plane gpu (● g grid plane))) ((None) (unit)))
        (release-forward (● r forward))
        (set! (● r image) (None))
        (unlock-manager! (● r manager))))

    (define (found (table (Table T)) (name String) (what String)) (→ T) (∀ (T))
      (match (table-ref table name)
        ((Some x) x)
        ((None) (panic (string-append "the renderer's pack has no " what " named " name)))))
    (define (pack-mesh (r Renderer) (name String)) (→ (Handle MeshResource))
      (found (● r pack meshes) name "mesh"))

    ;; ---- Instances ----

    ;; Each draw's instances: their bones, in the frame's order, and a
    ;; record each, naming its first bone, its frame, and its mesh's skin.
    (define (placed-draws (r Renderer) (draws (List Draw))) (→ (List Instanced))
      (let loop ((left draws) (bone 0) (record 0) (bones (Nil)) (records (Nil)) (out (Nil)))
        (match left
          ((Nil)
           (unless (null? bones)
             (write-bones! (● r forward)
                           (pack (ann (shape) (Shape Mat4x4f)) (concatenate (reverse bones))))
             (write-records! (● r forward) (pack placing-shape (concatenate (reverse records)))))
           (reverse out))
          ((Cons d rest)
           (let* ((slot (found (● r meshes) (● d mesh) "mesh"))
                  (n (● slot bones))
                  (k (length (● d frames))))
             (checked-draw d slot)
             (loop rest (+ bone (* k n)) (+ record k) (Cons (● d bones) bones)
                   (Cons (instance-records d slot bone) records)
                   (Cons (new Instanced
                           (model (● slot model))
                           (bound (● slot bound))
                           (first (i64->i32 record))
                           (count (i64->i32 k))
                           (roots (every-nth (● d bones) n)))
                         out)))))))
    ;; A draw gives k·n bones, and frame IDs every material of its mesh has.
    (define (checked-draw (d Draw) (slot MeshSlot)) (→ Unit)
      (unless (= (length (● d bones)) (* (length (● d frames)) (● slot bones)))
        (panic "a draw needs its mesh's bones for each instance"))
      (unless (every? (lambda (f) (and (>= f 0) (< f (● slot frames)))) (● d frames))
        (panic "a frame ID names no frame of the mesh's materials")))
    (define (instance-records (d Draw) (slot MeshSlot) (bone I64)) (→ (List Placing))
      (map-indexed (lambda (i f)
                     (new Placing
                       (bone (i64->i32 (+ bone (* i (● slot bones)))))
                       (frame (i64->i32 f))
                       (influence (i64->i32 (● slot influence)))
                       (prefix (i64->i32 (● slot prefix)))))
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
                    (v4 (/ (● turned x) length)
                        (/ (● turned y) length)
                        (/ (● turned z) length)
                        (● axis w)))))))
    ;; Each placement's light set, its name looked up once.
    (define (resolved-lights (r Renderer) (placements (List PlacedLights)))
      (→ (List (Pair PlacedLights LightSet)))
      (map (lambda (p)
             (new Pair
               (first p)
               (second (found (● r lights) (● p lights) "light set"))))
           placements))
    (define (fixture? (p (Pair PlacedLights LightSet))) (→ Bool)
      (match (● p second) ((Fixtures _) #t) ((Moving _) #f)))
    (define (placed (fixed Bool) (resolved (List (Pair PlacedLights LightSet)))) (→ (List Punctual))
      (concatenate
       (map (lambda (p)
              (match (● p second)
                ((Fixtures lights) (map (lambda (l) (placed-light (● p first transform) l)) lights))
                ((Moving lights) (map (lambda (l) (placed-light (● p first transform) l)) lights))))
            (filter (lambda (p) (if fixed (fixture? p) (not (fixture? p)))) resolved))))
    ;; The frame's light grid, binned again only when it places other
    ;; fixtures or more moving lights than it has room for, then its moving
    ;; lights; and whether any light shades the frame.
    (define (light-inputs! (r Renderer) (placements (List PlacedLights))) (→ (Pair Plane Bool))
      (let* ((resolved (resolved-lights r placements))
             (fixtures (placed #t resolved))
             (moving (placed #f resolved))
             (key (serialize (map (lambda (p) (● p first)) (filter fixture? resolved))))
             (grid (match (● r grid)
                     ((Some g) (if (and (bytes=? (● g key) key) (<= (length moving) (● g capacity)))
                                   g
                                   (rebinned! r key fixtures (length moving))))
                     ((None) (rebinned! r key fixtures (length moving))))))
        (update-moving-lights! (● r manager gpu) (● grid grid) moving)
        (new Pair
          (first (● grid grid plane))
          (second (not (and (null? fixtures) (null? moving)))))))
    (define (rebinned! (r Renderer) (key Bytes) (fixtures (List Punctual)) (moving I64)) (→ Grid)
      (match (● r grid)
        ((Some old) (release-plane (● r manager gpu) (● old grid plane)))
        ((None) (unit)))
      (let* ((capacity (min 2730 (max 8 (* 2 moving))))
             (g (new Grid
                  (key key)
                  (grid (light-grid (● r manager gpu) fixtures capacity))
                  (capacity capacity))))
        (set! (● r grid) (Some g))
        g))
    (define (bytes=? (a Bytes) (b Bytes)) (→ Bool)
      (and (= (array-length a) (array-length b))
           (every? (lambda (i) (= (u8->i32 (array-ref a i)) (u8->i32 (array-ref b i))))
                   (iota (array-length a)))))

    ;; Each directional light shining, with the cascades its name resolves
    ;; to, looked up once: the one casting shadows, or else the first, is
    ;; the key light, and the others shine unshadowed.
    (record ShiningSlot
      ((shining Shining)
       (cascades (Option Cascades))))
    (define (resolved-shining (r Renderer) (shining (List Shining)))
      (→ (Pair (Option ShiningSlot) (List ShiningSlot)))
      (let* ((lit (map (lambda (s) (new ShiningSlot (shining s)
                                        (cascades (found (● r directional)
                                                         (● s light)
                                                         "directional light"))))
                       shining))
             (shadowed (filter (lambda (l) (match (● l cascades) ((Some _) #t) ((None) #f))) lit)))
        (unless (<= (length shadowed) 1)
          (panic "a frame's directional lights cast at most one shadow"))
        (match (match shadowed ((Nil) lit) (_ shadowed))
          ((Cons key _)
           (new Pair (first (Some key)) (second (filter (lambda (l) (not (eq-lit? l key))) lit))))
          ((Nil) (new Pair (first (None)) (second (Nil)))))))
    (define (eq-lit? (a ShiningSlot) (b ShiningSlot))
      (→ Bool)
      (string=? (● a shining light) (● b shining light)))
    (define (key-light (key (Option ShiningSlot))) (→ KeyLight)
      (match key
        ((Some l) (let ((k (● l shining)))
                    (new KeyLight
                      (direction (● k direction))
                      (color (● k irradiance))
                      (disc (● k disc))
                      (cascades (● l cascades)))))
        ((None)
         (new KeyLight
           (direction (v3 0.0 1.0 0.0))
           (color (v3 0.0 0.0 0.0))
           (disc 1.0)
           (cascades (None))))))
    (define (beams (others (List ShiningSlot))) (→ (List Beam))
      (map (lambda (l)
             (new Beam (direction (● l shining direction)) (irradiance (● l shining irradiance))))
           others))

    ;; ---- Drawing ----

    (define (tone-name (t Tone)) (→ String)
      (match t ((Filmic) "filmic") ((Neutral) "neutral") (_ "photographic")))
    (define (checked (f RendererFrame)) (→ RendererFrame)
      (let ((w (● f width)) (h (● f height)) (samples (● f samples)) (cascade (● f cascade)))
        (unless (and (> w 0) (<= w 16384) (> h 0) (<= h 16384) (or (= samples 1) (= samples 4))
                     (> (● f exposure) 0.0) (>= cascade -1) (<= cascade 2))
          (panic "invalid renderer frame"))
        f))
    ;; A frame encoded: the forward context sized and toned for it, its
    ;; draws placed and its lights binned, then its passes.
    (define (encode! (r Renderer) (f RendererFrame) (encoder GpuCommandEncoder)) (→ Plane)
      (let* ((f (checked f))
             (forward (resize-forward (● r forward) (● f width) (● f height) (● f samples)))
             (shining (resolved-shining r (● f shining)))
             (key (key-light (● shining first))))
        (unless (string=? (tone-name (● f tone)) (tone-name (● r tone)))
          (retone-forward! forward (● f tone))
          (set! (● r tone) (● f tone)))
        (set-directional-lights! forward (beams (● shining second)))
        (set! (● forward inspect) (● f cascade))
        (set! (● forward shading) (● f shading))
        (let* ((draws (placed-draws r (● f draws)))
               (lights (light-inputs! r (● f lights))))
          (draw-forward encoder forward draws (found (● r skies) (● f sky) "sky") key
                        (● lights first) (● lights second) (● f camera) (● f exposure)))))
    (define (completed! (r Renderer) (p Plane) (f RendererFrame)) (→ Plane)
      (set! (● r image) (Some p))
      (set! (● r width) (● f width))
      (set! (● r height) (● f height))
      (match (manager-recording (● r manager))
        ((Some out) (write-entry! out "frame" (serialize f)))
        ((None) (unit)))
      p)
    (define (render! (r Renderer) (f RendererFrame)) (→ Plane)
      (let* ((gpu (● r manager gpu))
             (encoder ((● gpu create-command-encoder)))
             (p (encode! r f encoder)))
        ((● gpu submit) (list ((● gpu finish) encoder)))
        (completed! r p f)))
    ;; A frame drawn and composed onto `surface` in one submission.
    (define (present-render! (r Renderer) (f RendererFrame) (surface Image)) (→ Unit)
      (let* ((gpu (● r manager gpu))
             (encoder ((● gpu create-command-encoder)))
             (p (encode! r f encoder)))
        (present! gpu (compositor! (● r manager)) encoder (● p view) surface)
        ((● gpu submit) (list ((● gpu finish) encoder)))
        (completed! r p f)
        (unit)))

    (define (renderer-forward (r Renderer)) (→ Forward) (● r forward))
    (define (renderer-output (r Renderer)) (→ Plane)
      (match (● r image) ((Some p) p) (_ (panic "renderer has no completed frame"))))
    (define (renderer-size (r Renderer)) (→ (Pair I32 I32))
      (new Pair (first (● r width)) (second (● r height))))

    ;; ---- Replay ----

    ;; A recording's entries, up to `limit` of them, drawn again: each pack
    ;; becomes a renderer in place of the last, whose resources are then
    ;; freed, and each frame is drawn by it. The renderer of the last pack
    ;; and its resources, which `release-replayed!` lets go.
    (record Replayed
      ((renderer Renderer)
       (restored Restored)))
    (define (release-replayed! (m ResourceManager) (r Replayed)) (→ Unit)
      (release-renderer! (● r renderer))
      (free-restored! m (● r restored)))
    (record Replaying
      ((last (Option Replayed))))
    (define (replay (m ResourceManager) (in InputPort) (limit (Option I64))) (→ (Option Replayed))
      (let ((state (new Replaying (last (None)))))
        (read-entries! in limit
                       (lambda (e)
                         (cond
                          ((string=? (● e kind) "pack")
                           (let ((restored (restore-pack m (deserialize (● e bytes)))))
                             (match (● state last)
                               ((Some old) (release-replayed! m old))
                               ((None) (unit)))
                             (set! (● state last)
                                   (Some
                                    (new Replayed (renderer (make-renderer m (● restored pack) 1))
                                         (restored restored))))))
                          ((string=? (● e kind) "frame")
                           (match (● state last)
                             ((Some r) (render! (● r renderer) (deserialize (● e bytes))) (unit))
                             ((None) (panic "a recorded frame comes before any pack"))))
                          (else (panic (string-append "unknown recording entry: " (● e kind)))))))
        (● state last)))))
