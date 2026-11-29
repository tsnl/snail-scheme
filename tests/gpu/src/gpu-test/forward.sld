;; Read actual attachment values, before tone mapping. Left: a cutout over a
;; blended blue box and opaque green backing. Center: convex red and blue
;; shells. Right: one packed ORM image with occluded and open halves. Each
;; part is a mesh of its own, all drawing with one palette, so a frame can
;; place them apart or leave some out. The sun casts shadows; a frame lit
;; by the flat light casts none.
(define-library (gpu-test forward)
  (export forward-material-check)
  (import
   (snail core base)
   (snail core table)
   (only (snail core io) InputPort OutputPort)
   (snail shell graphics resources)
   (prefix (snail shell graphics renderer) api:)
   (snail shell gpu)
   (snail shell resource)
   (snail shell little-endian)
   (only (snail shell game rigid-body) V3 v3 v+ v- scaled dot cross squared unit-vector)
   (snail shell graphics pod)
   (only (snail shell graphics animation) v4 product-column unit-matrix)
   (snail shell graphics raster)
   (snail shell graphics compositor)
   (snail shell graphics still)
   (snail shell graphics gltf)
   (snail shell graphics forward scene)
   (snail shell graphics forward render)
   (snail shell graphics scene)
   (snail shell wire)
   (only (snail shell graphics forward environment) furnace-bytes)
   (only (snail shell graphics passes) Neutral))
  (begin
    (define (camera (z F32)) (→ Camera3D)
      (camera-3d (new Vec3f (x 0.0) (y 0.0) (z z)) (new Vec3f (x 0.0) (y 0.0) (z 0.0))
                 (Parallel 2.0) 3.0))
    (define toward (→ V3) (v3 0.0 0.0 1.0))
    (define (part-name (i I64)) (→ String) (string-append "part-" (show i)))
    ;; One instance of each part, each placed by its bone.
    (define (drawn (parts (List I64)) (bones (List Mat4x4f))) (→ (List api:Draw))
      (map (lambda (pair)
             (new api:Draw
               (mesh (part-name (● pair first)))
               (bones (list (● pair second)))
               (frames (list 0))))
           (zip parts bones)))
    (define (still (parts (List I64))) (→ (List api:Draw))
      (drawn parts (map (lambda (_) unit-matrix) parts)))
    ;; The furnace's sky and no direct light, shadowed by the sun or by
    ;; the flat light, which casts none.
    (define (seen (z F32) (light String) (draws (List api:Draw))) (→ api:RendererFrame)
      (api:RendererFrame-shining-set
       (api:renderer-frame (camera z) 96 32 1 1.0 (Neutral) "sky" draws)
       (list (new api:Shining
               (light light)
               (direction toward)
               (irradiance (v3 0.0 0.0 0.0))
               (disc 1.0)))))
    (define (frame (gpu Gpu) (r api:Renderer) (f api:RendererFrame)) (→ Bytes)
      (api:render! r f)
      (read-linear gpu (api:renderer-forward r)))
    (define (value (bytes Bytes) (x I64) (channel I64)) (→ F64)
      (let ((at (* 4 (+ channel (* 4 (+ (* 16 96) x))))))
        (f32->f64 (bits->f32 (i64->i32 (u32 bytes at))))))
    (define (check (ok Bool) (message String)) (→ Unit)
      (unless ok (panic (string-append "forward pixel check: " message))))
    (define (coverage (f Bytes)) (→ Unit)
      (check (and (> (value f 24 0) 0.95) (< (value f 24 2) 0.07)) "covered cutout writes depth")
      (check (and (> (value f 8 1) 0.46) (> (value f 8 2) 0.46) (< (value f 8 0) 0.07))
             "hole reveals blue over zero-alpha opaque green"))
    ;; Project the same opaque backing and leaf-covered point into the camera
    ;; and cascade zero. A BLEND caster or a solid card produces the wrong Z.
    (define (check-depth (pixels Bytes) (view Camera3D) (w I64) (h I64) (x F32) (z F32)) (→ Unit)
      (let* ((p (product-column (● view view-projection) (v4 x 0.0 z 1.0)))
             (nx (/ (● p x) (● p w))) (ny (/ (● p y) (● p w)))
             (col (f32->i64 (* (+ nx 1.0) (* 0.5 (i64->f32 w)))))
             (row (f32->i64 (* (- 1.0 ny) (* 0.5 (i64->f32 h)))))
             (actual (bits->f32 (i64->i32 (u32 pixels (* 4 (+ col (* w row))))))))
        (check (< (abs (- actual (/ (● p z) (● p w)))) 0.00004)
               "camera or shadow depth disagrees with the alpha-tested silhouette")))
    ;; The sun's cascades, in the renderer's pack.
    (define (sun-cascades (r api:Renderer)) (→ Cascades)
      (match (table-ref (● r pack directional) "sun")
        ((Some light)
         (match (● (handle-value light) cascades)
           ((Some c) c)
           ((None) (panic "the sun casts no shadow"))))
        ((None) (panic "the pack has no sun"))))
    (define (cutout-depths (gpu Gpu) (r api:Renderer)) (→ Unit)
      (let* ((cam (camera 8.0))
             (depth (read-plane gpu (● (api:renderer-forward r) target depth) 96 32 4))
             (cascades (sun-cascades r))
             (p (new Plane (texture (● cascades texture)) (view (list-ref (● cascades layers) 0))))
             (map (read-plane gpu p 1024 1024 4))
             (sun (list-ref (cascade-views cam toward 1024) 0)))
        (check-depth depth cam 96 32 -2.48 0.05)
        (check-depth depth cam 96 32 -1.52 1.05)
        (check-depth map sun 1024 1024 -2.48 0.05)
        (check-depth map sun 1024 1024 -1.52 1.05)))
    (define (painter (a Bytes) (b Bytes)) (→ Unit)
      (check (> (- (value a 48 0) (value a 48 2)) 0.20) "near red shell blends over blue")
      (check (> (- (value b 48 2) (value b 48 0)) 0.20) "blue becomes the nearer shell"))
    ;; The scene crosses a trace as bytes and comes back the same.
    (define (occlusion (gpu Gpu) (r api:Renderer) (parts (List I64)) (ambient Bytes)) (→ Unit)
      (check (> (- (value ambient 88 0) (value ambient 72 0)) 0.80)
             "red ORM channel modulates ambient")
      (let* ((lit (api:RendererFrame-shining-set
                   (seen 8.0 "flat" (still parts))
                   (list (new api:Shining
                           (light "flat")
                           (direction toward)
                           (irradiance (v3 2.0 2.0 2.0))
                           (disc 1.0)))))
             (direct (frame gpu r (deserialize (serialize lit))))
             (dark (- (value direct 72 0) (value ambient 72 0)))
             (open (- (value direct 88 0) (value ambient 88 0))))
        (check (and (> dark 0.40) (< (abs (- dark open)) 0.04)) "AO leaves direct light intact")))
    ;; The output is scaled and swizzled by the compositor. A raw byte copy
    ;; between this RGBA16F source and BGRA8 destination would be invalid.
    (define (composition (gpu Gpu)) (→ Unit)
      (let* ((input (make-plane gpu
                                "test/float"
                                1
                                2
                                (Rgba16Float)
                                (list (TextureBinding) (TextureCopyDst))))
             (output (make-plane gpu
                                 "test/bgra"
                                 3
                                 4
                                 (Bgra8Unorm)
                                 (list (RenderAttachment) (TextureCopySrc))))
             (blit (make-compositor gpu (Bgra8Unorm))) (encoder ((● gpu create-command-encoder)))
             (pixels (map (lambda (n) (i32->u8 (i64->i32 n)))
                          (list 0 60 0 52 0 56 0 60 0 0 0 60 0 0 0 60))))
        ((● gpu write-texture) (whole-texture (● input texture)) 8 1 2 (list->array pixels))
        (composite! gpu blit encoder (● input view) (● output view))
        ((● gpu submit) (list ((● gpu finish) encoder)))
        (let ((read (read-rgba gpu output 3 4)))
          (check (and (<= (abs (- (u8->i32 (array-ref read 0)) 128)) 1)
                      (= (u8->i32 (array-ref read 1)) 64)
                      (= (u8->i32 (array-ref read 2)) 255) (= (u8->i32 (array-ref read 37)) 255))
                 (string-append "scaled float-to-BGRA presentation, got "
                                (string-join
                                 (map (lambda (x) (show (u8->i32 x))) (array->list read))
                                 " "))))
        (release-plane gpu input) (release-plane gpu output) (release-compositor gpu blit)))
    (define (translated (x F32) (y F32) (z F32)) (→ Mat4x4f)
      (new Mat4x4f (x (● unit-matrix x)) (y (● unit-matrix y))
           (z (● unit-matrix z)) (w (v4 x y z 1.0))))
    (define (check-scene-graph (g Gltf)) (→ Unit)
      (let* ((child (ModelNode "box.gltf"))
             (root (GroupNode (translated 4.0 0.0 0.0)
                              (list child (GroupNode (translated 0.0 3.0 0.0) (list child)))))
             (reads (make-array 1 (ann 0 I64)))
             (copies (scene-geometry (deserialize (serialize root))
                                     (lambda (path)
                                       (check (string=? path "box.gltf") "recorded asset path")
                                       (array-set! reads 0 (+ 1 (array-ref reads 0))) g)))
             (a (gltf-bounds g)) (b (gltf-bounds copies)))
        (check
         (and (= (array-ref reads 0) 1) (= (length (● copies placed)) (* 2 (length (● g placed))))
              (= (length (● copies buffers)) (length (● g buffers)))
              (< (abs (- (- (list-ref (● b first) 0) (list-ref (● a first) 0)) 4.0)) 0.001)
              (< (abs (- (- (list-ref (● b second) 1) (list-ref (● a second) 1)) 3.0)) 0.001))
         "recorded group hierarchy composes transforms and shares model buffers")))
    ;; The shells placed apart by their bones: the blue one comes nearer.
    (define (moving-painter (gpu Gpu) (r api:Renderer) (parts (List I64))) (→ Unit)
      (painter (frame gpu r (seen 8.0 "flat" (still parts)))
               (frame gpu r (seen 8.0 "flat"
                                  (drawn parts (list unit-matrix unit-matrix unit-matrix
                                                     (translated 0.0 0.0 -1.6)
                                                     (translated 0.0 0.0 0.8)
                                                     unit-matrix))))))
    (record TraceText
      ((chunks (List String))
       (at I64)))
    (define (trace-source (t TraceText)) (→ InputPort)
      (let ((text (string-concatenate (reverse (● t chunks)))))
        (new InputPort (read-char (lambda () (let ((i (● t at)))
                                               (if (= i (string-length text)) (None)
                                                   (begin
                                                     (set! (● t at) (+ i 1))
                                                     (Some (string-ref text i))))))))))
    ;; A renderer of each part as a mesh, all with the glTF's palette; the
    ;; sun, which casts shadows, and the flat light; and the furnace's sky;
    ;; and what releases the renderer and frees them all.
    (record Parts
      ((renderer api:Renderer)
       (finish (Fn → Unit))))
    (define (parts-renderer (m ResourceManager) (g Gltf)) (→ Parts)
      (let* ((none (lambda ((_ (List String))) (→ (List Bytes)) (Nil)))
             (palette (gltf-palette m g none (None)))
             (pack (resource-pack
                    (map-indexed (lambda (i p)
                                   (entry (part-name i)
                                          (make-mesh m
                                                     (Gltf-placed-set g (list p))
                                                     none
                                                     palette
                                                     (None))))
                                 (● g placed))
                    (Nil)
                    (list (entry "sun" (make-directional-light m (Some 1024)))
                          (entry "flat" (make-directional-light m (None))))
                    (list (entry "sky" (make-sky-resource m furnace-bytes)))))
             (r (api:make-renderer m pack 1)))
        (new Parts
          (renderer r)
          (finish (lambda () (api:release-renderer! r) (free-pack! m pack) (free! m palette))))))
    ;; A frame without the opaque and masked parts shows the blended box
    ;; through where the cutout was; a renderer replaying the recording of
    ;; all three frames ends where this one did.
    (define (selected-parts (gpu Gpu) (g Gltf)) (→ Unit)
      (let* ((trace (new TraceText (chunks (Nil)) (at 0)))
             (out (new OutputPort
                    (write-string (lambda (s) (set! (● trace chunks) (Cons s (● trace chunks)))))))
             (m (make-resource-manager gpu (Some out)))
             (made (parts-renderer m g))
             (r (● made renderer))
             (parts (iota (length (● g placed))))
             (blend? (lambda ((p Placed)) (→ Bool)
                       (blended-material?
                        (● (list-ref (● g materials) (● p primitive material)) alpha))))
             (blended (map (lambda (pair) (● pair second))
                           (filter (lambda (pair) (blend? (● pair first)))
                                   (zip (● g placed) parts)))))
        (coverage (frame gpu r (seen 8.0 "sun" (still parts))))
        (check (> (value (frame gpu r (seen 8.0 "sun" (still blended))) 24 2) 0.4)
               "deselected cutout still visible")
        (frame gpu r (seen 8.0 "sun" (still parts)))
        ((● made finish))
        (release-resource-manager! m)
        (let* ((again (make-resource-manager gpu (None)))
               (replayed (match (api:replay again (trace-source trace) (None))
                           ((Some r) r)
                           ((None) (panic "the recording has no pack"))))
               (replay (● replayed renderer)))
          (coverage (read-linear gpu (api:renderer-forward replay)))
          (cutout-depths gpu replay)
          (api:release-replayed! again replayed)
          (release-resource-manager! again))))
    (define (forward-material-check (gpu Gpu) (resources Resources)) (→ String)
      (let* ((model (read-gltf (read-resource resources (link-file "materials.gltf")) ""))
             (m (make-resource-manager gpu (None)))
             (made (parts-renderer m model))
             (r (● made renderer))
             (parts (iota (length (● model placed))))
             (initial (frame gpu r (seen 8.0 "sun" (still parts))))
             (_ (cutout-depths gpu r))
             (reverse (frame gpu r (seen -8.0 "flat" (still parts)))))
        (coverage initial)
        (painter initial reverse)
        (occlusion gpu r parts initial)
        (moving-painter gpu r parts)
        ((● made finish))
        (release-resource-manager! m)
        (selected-parts gpu model)
        (check-scene-graph model)
        (composition gpu)
        "forward: opaque, masked camera and cascade depth, sorted blend, indirect occlusion and float-to-BGRA presentation"))))
