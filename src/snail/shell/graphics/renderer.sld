;; A renderer draws one `RendererFrame` at a time with the resources of one
;; `ResourcePack` ((snail shell graphics resources)), which it is made with
;; and keeps unchanged until it is released. A frame is plain data naming
;; them: the meshes drawn, each instance's bones and material frame, the
;; lights placed, the sky and the ground field. To draw with other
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
          RendererFrame-field-set
          RendererFrame-shading-set
          RendererFrame-cascade-set
          renderer-frame
          Draw
          PlacedLights
          Shining
          render!
          present-render!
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
    ;; placed; the ground field the ground materials read; and the draws.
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
       (field (Option String))
       (draws (List Draw)))
      (deriving Serialize Deserialize))
    ;; A frame of no directional lights, no lights and no ground field.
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
        (field (None)) (draws draws)))

    ;; ---- Renderers ----

    ;; The light grid binned for a frame's fixtures, which it keeps for as
    ;; long as frames place the same ones.
    (record Grid
      ((key Bytes)
       (grid LightGrid)
       (capacity I64)))
    ;; The manager and the pack; the forward context; each palette's
    ;; materials bound with their frames' place in the frame table, by
    ;; palette; each skinned mesh's first influence, by mesh; the light
    ;; grid; the ground of a frame that names no field; and the last
    ;; frame's image and size.
    (record Renderer
      ((manager ResourceManager)
       (pack ResourcePack)
       (forward Forward)
       (tone Tone)
       (bound (Table (Array BoundMaterial)))
       (influences (Table I64))
       (grid (Option Grid))
       (bare (Counted GroundField))
       (image (Option Plane))
       (width I32)
       (height I32)))

    ;; Each palette's frames end to end, each material's after the one
    ;; before; a material's first frame is its base.
    (define (frame-layout (palettes (List (Counted PaletteResource)))) (→ (List (List I64)))
      (reverse
       (● (fold-left (lambda (acc p)
                       (let ((tables (● p value palette frames)))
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
    (define (bind-palettes (r Renderer)) (→ Unit)
      (let* ((palettes (pack-palettes (● r pack))) (bases (frame-layout palettes)))
        (write-frames! (● r forward)
                       (pack frame-shape
                             (concatenate (map (lambda (p) (concatenate (● p value palette frames)))
                                               palettes))))
        (for-each (lambda (pair)
                    (set! (● r bound)
                          (table-set (● r bound) (show (● pair first id))
                                     (bind-palette (● r manager device)
                                                   (● pair first value palette)
                                                   (● pair second)))))
                  (zip palettes bases))))
    ;; Every skinned mesh's influences end to end, in name order.
    (define (lay-out-skins (r Renderer)) (→ Unit)
      (let loop ((names (list-sort string<? (table-keys (● r pack meshes)))) (at 0) (all (Nil)))
        (match names
          ((Nil) (write-influences! (● r forward) (array-concatenate (reverse all))))
          ((Cons name rest)
           (match (● (pack-mesh r name) value model skin)
             ((Some skin)
              (set! (● r influences) (table-set (● r influences) name at))
              (loop rest (+ at (● skin vertices)) (Cons (● skin bytes) all)))
             ((None) (loop rest at all)))))))

    ;; A renderer of `pack`, which it retains until it is released, drawing
    ;; with `in-flight` frames at once; only one is supported yet.
    (define (make-renderer (m ResourceManager) (pack ResourcePack) (in-flight I64)) (→ Renderer)
      (unless (= in-flight 1) (panic "a renderer draws one frame in flight"))
      (retain-pack! pack)
      (let ((r (new Renderer
                 (manager m)
                 (pack pack)
                 (forward (make-forward (● m device) (Photographic)))
                 (tone (Photographic))
                 (bound (empty-table))
                 (influences (empty-table))
                 (grid (None))
                 (bare (make-field m 1 1 (v4 0.0 0.0 0.0 0.0)))
                 (image (None)) (width 0) (height 0))))
        (bind-palettes r)
        (lay-out-skins r)
        (match (manager-recording m)
          ((Some out) (write-entry! out "pack" (serialize (pack-source m pack))))
          ((None) (unit)))
        r))
    (define (release-renderer! (r Renderer)) (→ Unit)
      (let ((gpu (● r manager gpu)))
        (for-each (lambda (b) (release-materials gpu b)) (table-values (● r bound)))
        (match (● r grid) ((Some g) (release-plane gpu (● g grid plane))) ((None) (unit)))
        (release! (● r bare))
        (release-forward (● r forward))
        (release-pack! (● r pack))
        (set! (● r image) (None))))

    (define (found (table (Table T)) (name String) (what String)) (→ T) (∀ (T))
      (match (table-ref table name)
        ((Some x) x)
        ((None) (panic (string-append "the renderer's pack has no " what " named " name)))))
    (define (pack-mesh (r Renderer) (name String)) (→ (Counted MeshResource))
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
           (let* ((mesh (● (pack-mesh r (● d mesh)) value))
                  (model (● mesh model))
                  (n (+ 1 (match (● model skin) ((Some s) (● s joints)) ((None) 0))))
                  (k (length (● d frames))))
             (checked-draw d mesh n)
             (loop rest (+ bone (* k n)) (+ record k) (Cons (● d bones) bones)
                   (Cons (instance-records r d model bone n) records)
                   (Cons (new Instanced
                           (model model)
                           (bound (found (● r bound) (show (● mesh palette id)) "palette"))
                           (first (i64->i32 record))
                           (count (i64->i32 k))
                           (roots (every-nth (● d bones) n)))
                         out)))))))
    ;; A draw gives k·n bones, and frame IDs every material of its mesh has.
    (define (checked-draw (d Draw) (mesh MeshResource) (n I64)) (→ Unit)
      (let ((fewest (fold-left (lambda (low table) (min low (length table)))
                               9223372036854775807
                               (● mesh palette value palette frames))))
        (unless (= (length (● d bones)) (* (length (● d frames)) n))
          (panic "a draw needs its mesh's bones for each instance"))
        (unless (every? (lambda (f) (and (>= f 0) (< f fewest))) (● d frames))
          (panic "a frame ID names no frame of the mesh's materials"))))
    (define (instance-records (r Renderer) (d Draw) (model Model) (bone I64) (n I64))
      (→ (List Placing))
      (let ((influence (match (table-ref (● r influences) (● d mesh)) ((Some at) at) ((None) -1)))
            (skinned (match (● model skin) ((Some s) (● s vertices)) ((None) 0))))
        (map-indexed (lambda (i f)
                       (new Placing
                         (bone (i64->i32 (+ bone (* i n))))
                         (frame (i64->i32 f))
                         (influence (i64->i32 influence))
                         (prefix (i64->i32 (- (● model vertex-count) skinned)))))
                     (● d frames))))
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
    (define (placed (r Renderer) (fixed Bool) (placements (List PlacedLights))) (→ (List Punctual))
      (concatenate
       (map (lambda (p)
              (match (● (found (● r pack lights) (● p lights) "light set") value)
                ((Fixtures lights)
                 (if fixed (map (lambda (l) (placed-light (● p transform) l)) lights) (Nil)))
                ((Moving lights)
                 (if fixed (Nil) (map (lambda (l) (placed-light (● p transform) l)) lights)))))
            placements)))
    (define (fixture? (r Renderer) (p PlacedLights)) (→ Bool)
      (match (● (found (● r pack lights) (● p lights) "light set") value)
        ((Fixtures _) #t)
        ((Moving _) #f)))
    ;; The frame's light grid, binned again only when it places other
    ;; fixtures or more moving lights than it has room for, then its moving
    ;; lights; and whether any light shades the frame.
    (define (light-inputs! (r Renderer) (placements (List PlacedLights))) (→ (Pair Plane Bool))
      (let* ((fixtures (placed r #t placements))
             (moving (placed r #f placements))
             (key (serialize (filter (lambda (p) (fixture? r p)) placements)))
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

    ;; The frame's key light, the one casting shadows or else the first, and
    ;; the others, which shine unshadowed.
    (define (key-light (r Renderer) (shining (List Shining))) (→ KeyLight)
      (let* ((shadowed (filter (lambda (s) (casts? r s)) shining))
             (key (match shadowed
                    ((Cons k _) (Some k))
                    ((Nil) (match shining ((Cons k _) (Some k)) ((Nil) (None)))))))
        (unless (<= (length shadowed) 1)
          (panic "a frame's directional lights cast at most one shadow"))
        (match key
          ((Some k)
           (new KeyLight (direction (● k direction)) (color (● k irradiance)) (disc (● k disc))
                (cascades (● (found (● r pack directional) (● k light) "directional light")
                             value
                             cascades))))
          ((None)
           (new KeyLight
             (direction (v3 0.0 1.0 0.0))
             (color (v3 0.0 0.0 0.0))
             (disc 1.0)
             (cascades (None)))))))
    (define (casts? (r Renderer) (s Shining)) (→ Bool)
      (match (● (found (● r pack directional) (● s light) "directional light") value cascades)
        ((Some _) #t)
        ((None) #f)))
    (define (unshadowed (r Renderer) (shining (List Shining)) (key KeyLight)) (→ (List Beam))
      (map (lambda (s) (new Beam (direction (● s direction)) (irradiance (● s irradiance))))
           (match (filter (lambda (s) (casts? r s)) shining)
             ((Cons k _) (filter (lambda (s) (not (string=? (● s light) (● k light)))) shining))
             ((Nil) (match shining ((Cons _ rest) rest) ((Nil) (Nil)))))))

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
             (key (key-light r (● f shining))))
        (unless (string=? (tone-name (● f tone)) (tone-name (● r tone)))
          (retone-forward! forward (● f tone))
          (set! (● r tone) (● f tone)))
        (set-directional-lights! forward (unshadowed r (● f shining) key))
        (set! (● forward inspect) (● f cascade))
        (set! (● forward shading) (● f shading))
        (let* ((draws (placed-draws r (● f draws)))
               (lights (light-inputs! r (● f lights)))
               (ground (match (● f field)
                         ((Some name)
                          (● (found (● r pack fields) name "ground field") value ground))
                         ((None) (● r bare value ground)))))
          (draw-forward encoder forward draws (● (found (● r pack skies) (● f sky) "sky") value) key
                        (● lights first) (● lights second) ground (● f camera) (● f exposure)))))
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
    ;; becomes a renderer in place of the last, and each frame is drawn by
    ;; it. The renderer of the last pack, which the caller releases.
    (record Replaying
      ((renderer (Option Renderer))))
    (define (replay (m ResourceManager) (in InputPort) (limit (Option I64))) (→ (Option Renderer))
      (let ((state (new Replaying (renderer (None)))))
        (read-entries! in limit
                       (lambda (e)
                         (cond
                          ((string=? (● e kind) "pack")
                           (let* ((pack (restore-pack m (deserialize (● e bytes))))
                                  (next (make-renderer m pack 1)))
                             (release-pack! pack)
                             (match (● state renderer)
                               ((Some old) (release-renderer! old))
                               ((None) (unit)))
                             (set! (● state renderer) (Some next))))
                          ((string=? (● e kind) "frame")
                           (match (● state renderer)
                             ((Some r) (render! r (deserialize (● e bytes))) (unit))
                             ((None) (panic "a recorded frame comes before any pack"))))
                          (else (panic (string-append "unknown recording entry: " (● e kind)))))))
        (● state renderer)))))
