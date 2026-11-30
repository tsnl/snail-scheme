;; Training Gaussian splats: the differentiable renderer as a tensor
;; graph, a training step with densification and the opacity reset, the
;; same graph drawing a view tile by tile, and COLMAP's sparse
;; reconstructions, which training starts from.
(define-library (snail shell graphics splat-train)
  (export
   Cloud
   Placement
   splat-params
   cloud-views
   Sensor
   camera-param
   Projection
   project
   rotation-matrices
   normalized-rows
   Rendering
   Purpose
   Training
   Viewing
   render
   ssim
   photometric-loss
   rgba8-image
   Stats
   stats-params
   texel-pitch
   training-step
   densification
   opacity-reset
   nearest-distances
   rate-of-means
   Splat-View
   make-splat-view
   write-view-camera
   encode-splat-view
   view-entries
   present-splat-view
   release-splat-view
   Colmap-Camera
   Colmap-Image
   Colmap-Point
   read-cameras
   read-images
   read-points
   image-rotation
   image-center
   poses-up
   camera-sized
   camera-values)
  (import
   (snail core base)
   (only (snail shell math) exp log)
   (only (snail shell graphics kernel) tiles)
   (snail shell graphics shaders)
   (rename (snail shell tensor)
           (exp tensor-exp)
           (log tensor-log))
   (snail shell tensor grad)
   (snail shell tensor adam)
   (only (snail shell gpu)
         Gpu
         Gpu-Shader-Module
         Gpu-Render-Pipeline
         Gpu-Bind-Group
         Gpu-Compute-Pass
         Gpu-Render-Pass
         Texture-Format
         Shader-Module-Descriptor
         Render-Pipeline-Descriptor
         Fragment-State
         Color-Target
         Triangle-List
         Cull-None
         Bind-Group-Descriptor
         Render-Pipeline
         Buffer-Entry
         Bind-Group-Object
         Pipeline-Object
         Module-Object
         create-bind-group
         create-render-pipeline
         create-shader-module
         destroy
         draw
         set-bind-group
         set-pipeline)
   (snail shell graphics pod)
   (only (snail shell graphics splat)
         Splats
         Splat-Camera
         gaussian-shape
         gaussian-word
         harmonic-words
         harmonic-half)
   (snail shell tensor fuse)
   (snail shell tensor lower)
   (only (snail shell tensor eval) bytes->values))
  (begin

    ;; ---- The differentiable renderer ----

    ;; Gaussian splatting as a differentiable tensor graph, the renderer 3DGS
    ;; training descends through (Kerbl et al., 2023): `render` draws a cloud
    ;; of gaussian params from a camera param into an image, and `grad`
    ;; differentiates the loss of that image back to every param.
    ;;
    ;;   (let* ((cloud (splat-params 100000))
    ;;          (drawn (render cloud (camera-param) (new Sensor (width 1237) (height 822) (capacity 4000000)) (Training)))
    ;;          (loss (photometric-loss (● drawn image) (param "target" (list 822 1237 3) (Float)) 0.2)))
    ;;     (grad loss (cloud-views cloud)))
    ;;
    ;; Projection is ordinary tensor operations, so `grad` derives its
    ;; gradient: each gaussian's rotation and scale make its covariance, the
    ;; camera carries it to the screen linearized at its center (EWA), and its
    ;; spherical harmonics give its color from the camera's eye. A cloud a
    ;; viewer poses is placed first, each gaussian by its own affine map.
    ;; Binning gaussians into 16x16-pixel tiles is custom kernels around a
    ;; sort by depth and a stable sort by tile (splat-tiles, splat-count,
    ;; splat-keys, splat-ranges), and passes no gradient. Rasterizing is a
    ;; custom node (splat-forward); rendered for training, it keeps what its
    ;; adjoint, another (splat-backward), starts from, and rendered for
    ;; viewing, only the image. SSIM is fused into a custom node too
    ;; (splat-ssim), whose window's moments never fill a buffer, with an
    ;; adjoint of its own.
    ;;
    ;; The camera is a param of 16 floats: the world-to-camera rotation's rows,
    ;; its translation, then fx, fy, cx, cy, in COLMAP's convention, the camera
    ;; looking down +z with +y down the image and pixel (x, y) centered at
    ;; (x + 0.5, y + 0.5).

    ;; ---- Params ----

    ;; A cloud's params, each a row a gaussian: its center; the logarithm
    ;; of its scale on each axis; its rotation, a quaternion x y z w not
    ;; yet normalized; its opacity's logit; and its spherical harmonics'
    ;; coefficients by degree, 1, 3, 5 and 7 of them for each of red, green
    ;; and blue. Those are trained. `live` is 1 for a gaussian drawn and 0
    ;; for a row not yet used, and `degrees` 1 or 0 for whether each
    ;; degree from 1 to 3 shades, which a schedule raises. `placement`
    ;; stands each gaussian in the world when its own frame is not the
    ;; world's; a cloud training fits has none.
    (record Cloud
      ((means View)
       (scales View)
       (rotations View)
       (opacities View)
       (dc View)
       (degree1 View)
       (degree2 View)
       (degree3 View)
       (live View)
       (degrees View)
       (placement (Option Placement))))

    (define (splat-params (count I64)) (→ Cloud)
      (new Cloud
        (means (param "means" (list count 3) (Float)))
        (scales (param "scales" (list count 3) (Float)))
        (rotations (param "rotations" (list count 4) (Float)))
        (opacities (param "opacities" (list count 1) (Float)))
        (dc (param "dc" (list count 1 3) (Float)))
        (degree1 (param "degree1" (list count 3 3) (Float)))
        (degree2 (param "degree2" (list count 5 3) (Float)))
        (degree3 (param "degree3" (list count 7 3) (Float)))
        (live (param "live" (list count 1) (Float)))
        (degrees (param "degrees" (list 3) (Float)))
        (placement (None))))

    ;; The params a cloud trains.
    (define (cloud-views (cloud Cloud)) (→ (List View))
      (list (● cloud means)
            (● cloud scales)
            (● cloud rotations)
            (● cloud opacities)
            (● cloud dc)
            (● cloud degree1)
            (● cloud degree2)
            (● cloud degree3)))

    ;; The image drawn and how many tile entries binning holds; entries
    ;; past it are dropped.
    (record Sensor
      ((width I64)
       (height I64)
       (capacity I64)))

    (define (camera-param) (→ View) (param "camera" (list 16) (Float)))

    (define (column (a View) (k I64)) (→ View) (narrow a 1 k 1))

    (define (camera-scalar (camera View) (k I64)) (→ View) (narrow camera 0 k 1))

    ;; ---- Placement ----

    ;; Where each gaussian stands when its own frame is not the world's: the
    ;; linear part of the affine map from its frame to the world's, n x 3 x
    ;; 3, and the map's offset, n x 3; and a map carrying a direction in
    ;; the world back into the gaussian's frame, where its harmonics were
    ;; fitted, n x 3 x 3: the linear part's inverse, up to a positive factor
    ;; that normalizing the direction removes.
    (record Placement
      ((linear View)
       (offset View)
       (unmapping View)))

    ;; Each center in the world, A m + b.
    (define (world-means (cloud Cloud)) (→ View)
      (match (● cloud placement)
        ((Some p) (+ (row-products (● p linear) (● cloud means)) (● p offset)))
        ((None) (● cloud means))))

    ;; Each covariance in the world, A Sigma A^T.
    (define (world-covariance (cloud Cloud)) (→ View)
      (let ((sigma (covariance cloud)))
        (match (● cloud placement)
          ((Some p) (matmul (matmul (● p linear) sigma) (transpose (● p linear))))
          ((None) sigma))))

    ;; Each row of `d`, a direction in the world, in its gaussian's frame.
    (define (own-directions (cloud Cloud) (d View)) (→ View)
      (match (● cloud placement)
        ((Some p) (normalized-rows (row-products (● p unmapping) d)))
        ((None) d)))

    ;; Each row of `v`, n x 3, by its matrix of `m`, n x 3 x 3.
    (define (row-products (m View) (v View)) (→ View)
      (reshape (matmul m (unsqueeze v 2)) (shape-of v)))

    ;; ---- Projection ----

    ;; What the rasterizer draws a gaussian by: its center in pixels, its
    ;; conic, color and opacity, and for binning its depth and radius in
    ;; pixels. The radius is 0 when the gaussian is culled: behind the near
    ;; plane, degenerate, or with its square of the radius about its center
    ;; off the image, as the reference culls. Densification counts the
    ;; views that drew a gaussian by this radius, so one merely in front of
    ;; the camera must not count. A culled gaussian's color is 0, chosen
    ;; by `where`, which lowering computes only where it is drawn: about
    ;; seven in ten of bicycle's gaussians are off a training view, and the
    ;; harmonics read 104 bytes a gaussian.
    (record Projection
      ((centers View)
       (conics View)
       (colors View)
       (opacities View)
       (depths View)
       (radii View)))

    (define (project (cloud Cloud) (camera View) (sensor Sensor)) (→ Projection)
      (let* ((rotation (reshape (narrow camera 0 0 9) (list 3 3)))
             (seen (+ (matmul (world-means cloud) (transpose rotation)) (narrow camera 0 9 3)))
             (depth (column seen 2))
             (near (maximum depth (scalar 0.2)))
             (screen (screen-covariance (world-covariance cloud) rotation seen near camera sensor))
             (conic (conic-of screen))
             (centers (concat (list (+ (* (camera-scalar camera 12) (/ (column seen 0) near))
                                       (camera-scalar camera 14))
                                    (+ (* (camera-scalar camera 13) (/ (column seen 1) near))
                                       (camera-scalar camera 15)))
                              1))
             (r (radius screen (● conic second)))
             (drawn (* (* (* (greater depth (scalar 0.2)) (greater (● conic second) (scalar 0.0)))
                          (on-sensor centers r sensor))
                       (● cloud live))))
        (new Projection
          (centers centers)
          (conics (● conic first))
          (colors (where drawn (shaded cloud camera drawn) (scalar 0.0)))
          (opacities (sigmoid (● cloud opacities)))
          (depths near)
          (radii (* drawn r)))))

    ;; 1 where the square of `r` pixels about a center overlaps the image.
    (define (on-sensor (centers View) (r View) (sensor Sensor)) (→ View)
      (let ((x (column centers 0))
            (y (column centers 1)))
        (* (* (greater (+ x r) (scalar 0.0))
              (less (- x r) (scalar (i64->f64 (● sensor width)))))
           (* (greater (+ y r) (scalar 0.0))
              (less (- y r) (scalar (i64->f64 (● sensor height))))))))

    ;; An unused row can have a zero quaternion and sit exactly at the eye.
    ;; Bound its squared norm before sqrt so both the row and its gradient
    ;; stay finite.
    (define (normalized-rows (v View)) (→ View)
      (/ v (sqrt (maximum (sum (square v) (list 1)) (scalar 1e-24)))))

    ;; R S S^T R^T, each gaussian's rotation from its normalized
    ;; quaternion, its scale the exponent of its param.
    (define (covariance (cloud Cloud)) (→ View)
      (let* ((q (normalized-rows (● cloud rotations)))
             (m (* (rotation-matrices q) (unsqueeze (tensor-exp (● cloud scales)) 1))))
        (matmul m (transpose m))))

    (define (rotation-matrices (q View)) (→ View)
      (let ((x (column q 0))
            (y (column q 1))
            (z (column q 2))
            (w (column q 3))
            (one (scalar 1.0))
            (two (scalar 2.0)))
        (reshape (concat (list (- one (* two (+ (* y y) (* z z))))
                               (* two (- (* x y) (* w z)))
                               (* two (+ (* x z) (* w y)))
                               (* two (+ (* x y) (* w z)))
                               (- one (* two (+ (* x x) (* z z))))
                               (* two (- (* y z) (* w x)))
                               (* two (- (* x z) (* w y)))
                               (* two (+ (* y z) (* w x)))
                               (- one (* two (+ (* x x) (* y y)))))
                         1)
                 (list (list-ref (shape-of q) 0) 3 3))))

    ;; J W Sigma W^T J^T, the Jacobian J of the pinhole at each center,
    ;; with the center's slope clamped to 1.3 times the field of view, as
    ;; the reference does, and 0.3 pixels^2 added to the diagonal: a
    ;; gaussian's (a, b, c) on the screen.
    (define (screen-covariance (sigma View)
                               (rotation View)
                               (seen View)
                               (near View)
                               (camera View)
                               (sensor Sensor))
      (→ View)
      (let* ((fx (camera-scalar camera 12))
             (fy (camera-scalar camera 13))
             (count (list-ref (shape-of seen) 0))
             (zero (zeros-like near))
             (x (* near
                   (clamped (/ (column seen 0) near)
                            (/ (scalar (* 0.65 (i64->f64 (● sensor width)))) fx))))
             (y (* near
                   (clamped (/ (column seen 1) near)
                            (/ (scalar (* 0.65 (i64->f64 (● sensor height)))) fy))))
             (jacobian (reshape (concat (list (/ (broadcast-to fx (shape-of near)) near)
                                              zero
                                              (negate (/ (* fx x) (* near near)))
                                              zero
                                              (/ (broadcast-to fy (shape-of near)) near)
                                              (negate (/ (* fy y) (* near near))))
                                        1)
                                (list count 2 3)))
             (t (matmul jacobian (broadcast-to rotation (list count 3 3))))
             (cov (reshape (matmul (matmul t sigma) (transpose t)) (list count 4))))
        (concat
         (list (+ (column cov 0) (scalar 0.3)) (column cov 1) (+ (column cov 3) (scalar 0.3)))
         1)))

    (define (clamped (a View) (limit View)) (→ View)
      (minimum (maximum a (negate limit)) limit))

    ;; The inverse of (a b; b c) as (a, b, c), and its determinant.
    (define (conic-of (screen View)) (→ (Pair View View))
      (let* ((a (column screen 0))
             (b (column screen 1))
             (c (column screen 2))
             (det (- (* a c) (* b b)))
             (safe (maximum det (scalar 1e-12))))
        (Pair (concat (list (/ c safe) (negate (/ b safe)) (/ a safe)) 1) det)))

    ;; Three standard deviations along the larger axis, in whole pixels.
    (define (radius (screen View) (det View)) (→ View)
      (let* ((middle (* (scalar 0.5) (+ (column screen 0) (column screen 2))))
             (larger (+ middle (sqrt (maximum (- (* middle middle) det) (scalar 0.1))))))
        (ceiling (* (scalar 3.0) (sqrt larger)))))

    ;; ---- Color ----

    ;; Each gaussian's harmonics in the direction from the eye, -R^T t, as
    ;; its own frame sees it, offset by 0.5 and kept from going below 0:
    ;; each degree's basis, a row, times its coefficients, as a matrix
    ;; product. Only where `drawn` is the basis or its products computed,
    ;; each chosen by `where` at its root, so whichever kernels fusing
    ;; puts them in skip a culled gaussian; elsewhere they are 0.
    (define (shaded (cloud Cloud) (camera View) (drawn View)) (→ View)
      (let* ((rotation (reshape (narrow camera 0 0 9) (list 3 3)))
             (eye (negate (matmul (reshape (narrow camera 0 9 3) (list 1 3)) rotation)))
             (d (own-directions cloud (normalized-rows (- (world-means cloud) eye))))
             (count (list-ref (shape-of d) 0))
             (basis (harmonic-basis d (reshape drawn (list count))))
             (degree (lambda (k coefficients)
                       (* (narrow (● cloud degrees) 0 (- k 1) 1)
                          (matmul (unsqueeze (narrow basis 1 (* k k) (+ (* 2 k) 1)) 1)
                                  coefficients))))
             (shade (where (unsqueeze drawn 2)
                           (+ (* (scalar 0.28209479177387814) (● cloud dc))
                              (+ (degree 1 (● cloud degree1))
                                 (+ (degree 2 (● cloud degree2)) (degree 3 (● cloud degree3)))))
                           (scalar 0.0))))
        (maximum (+ (reshape shade (list count 3)) (scalar 0.5)) (scalar 0.0))))

    ;; The real spherical harmonics of degrees 1 to 3, with the reference's
    ;; constants and signs, at their places among all 16: degree k's are
    ;; columns k^2 to k^2 + 2k. Column 0, degree 0's constant, is unused.
    ;; They are one map of each direction's row, so that their gradient
    ;; is one map too, which `grad` carries back through all sixteen at
    ;; once, and the map chooses them only where `drawn` is, 0 elsewhere,
    ;; at its root, so that its kernel skips a culled gaussian.
    (define (harmonic-basis (d View) (drawn View)) (→ View)
      (let* ((row (Load 0 (Float) (list 3)))
             (at (lambda (i) (Apply (Pick (list i)) (list row) (Float) (Nil))))
             (x (at 0))
             (y (at 1))
             (z (at 2))
             (k (lambda (c) (Literal c (Float))))
             (on (lambda (op a b) (Apply op (list a b) (Float) (Nil))))
             (times (lambda (a b) (on (Mul) a b)))
             (plus (lambda (a b) (on (Add) a b)))
             (minus (lambda (a b) (on (Sub) a b)))
             (xx (times x x))
             (yy (times y y))
             (zz (times z z)))
        (mapped (Apply
                 (Select)
                 (list
                  (Load 1 (Float) (Nil))
                  (Apply (Pack)
                         (list (k 0.0)
                               (times (k -0.4886025119029199) y)
                               (times (k 0.4886025119029199) z)
                               (times (k -0.4886025119029199) x)
                               (times (k 1.0925484305920792) (times x y))
                               (times (k -1.0925484305920792) (times y z))
                               (times (k 0.31539156525252005)
                                      (minus (times (k 2.0) zz) (plus xx yy)))
                               (times (k -1.0925484305920792) (times x z))
                               (times (k 0.5462742152960396) (minus xx yy))
                               (times (k -0.5900435899266435)
                                      (times y (minus (times (k 3.0) xx) yy)))
                               (times (k 2.890611442640554) (times (times x y) z))
                               (times (k -0.4570457994644658)
                                      (times y (minus (times (k 4.0) zz) (plus xx yy))))
                               (times (k 0.3731763325901154)
                                      (times z
                                             (minus (times (k 2.0) zz)
                                                    (times (k 3.0) (plus xx yy)))))
                               (times (k -0.4570457994644658)
                                      (times x (minus (times (k 4.0) zz) (plus xx yy))))
                               (times (k 1.445305721320277) (times z (minus xx yy)))
                               (times (k -0.5900435899266435)
                                      (times x (minus xx (times (k 3.0) yy)))))
                         (Float)
                         (list 16))
                  (Literal 0.0 (Float)))
                 (Float)
                 (list 16))
                (list d drawn)
                (list (list-ref (shape-of d) 0)))))

    ;; ---- Binning ----

    ;; The tiles of the sensor, `tile-side` pixels a side: binning gives a
    ;; gaussian an entry for each tile it reaches, and the rasterizers run
    ;; a workgroup a tile and an invocation a pixel.
    (define tile-side (→ I64) 16)
    (define (tiles-x (sensor Sensor)) (→ I64) (tiles (● sensor width) tile-side))
    (define (tiles-y (sensor Sensor)) (→ I64) (tiles (● sensor height) tile-side))
    (define (tile-count (sensor Sensor)) (→ I64) (* (tiles-x sensor) (tiles-y sensor)))

    ;; Sort enough whole bytes of a key to tell every tile on this sensor
    ;; apart.
    (define (tile-key-bits (sensor Sensor)) (→ I64)
      (let ((last (- (tile-count sensor) 1)))
        (cond ((< last 256) 8)
              ((< last 65536) 16)
              ((< last 16777216) 24)
              (else 32))))

    (define (constants (sensor Sensor) (count I64)) (→ String)
      (string-append "const WIDTH = " (repr (● sensor width)) "u;\n"
                     "const HEIGHT = " (repr (● sensor height)) "u;\n"
                     "const TILES_X = " (repr (tiles-x sensor)) "u;\n"
                     "const TILES_Y = " (repr (tiles-y sensor)) "u;\n"
                     "const TILE_COUNT = TILES_X * TILES_Y;\n"
                     "const TILE = " (repr tile-side) "u;\n"
                     "const TILE_PIXELS = TILE * TILE;\n"
                     "const COUNT = " (repr count) "u;\n"
                     "const CAPACITY = " (repr (● sensor capacity)) "u;\n"))

    (define (no-gradient (args (List View)) (outs (List (Option View)))) (→ (List (Option View)))
      (map (lambda (_) (None)) args))

    (define (kernel (code String) (entry String) (bindings (List I64)) (workgroups I64)) (→ Kernel)
      (new Kernel (code code) (entry entry) (bindings bindings) (workgroups workgroups)))

    (define (u32-port (name String) (count I64)) (→ Port)
      (new Port (name name) (shape (list count)) (etype (Unsigned))))

    ;; Each tile's entries, near to far: the sorted gaussian ids, each
    ;; tile's start and end in them, and how many entries the gaussians
    ;; asked for, which past the sensor's capacity were dropped, the
    ;; farthest first.
    (record Bins
      ((ids View)
       (ranges View)
       (entries View)))

    ;; Binning reads the gaussians as the rasterizer does, from `splats`,
    ;; and the radii of their squares from `p`. Only the gaussians that
    ;; reach a tile, about a quarter of a trained cloud in a view, are
    ;; sorted by depth and walked for their entries: a filter packs them,
    ;; in order, and the sort and `emit_keys` take its count, so a gaussian
    ;; reaching none costs only the count of its tiles. Ties in depth stay
    ;; in the gaussians' order, as when every gaussian was sorted. The
    ;; entries asked for, at most the capacity, are counted on the device,
    ;; and the tile sort and the ranges cover only those, the ranges'
    ;; workgroups taking the entries in turn as the sort's do: the capacity
    ;; costs memory, not time.
    (define (binned (p Projection) (splats View) (sensor Sensor)) (→ Bins)
      (let* ((count (list-ref (shape-of (● p centers)) 0))
             (code (lambda (text) (string-append (constants sensor count) splat-tiles-shader text)))
             (label (lambda (what) (string-append what " " (constants sensor count))))
             (radii (reshape (● p radii) (list count)))
             (counts (only-port (custom (new Custom
                                          (name (label "splat-count"))
                                          (kernels (list (kernel (code splat-count-shader)
                                                                 "count_tiles"
                                                                 (list 0 1 2)
                                                                 (tiles count 256))))
                                          (adjoint no-gradient))
                                        (list splats radii)
                                        (list (u32-port "counts" count)))))
             (reaching (filter-rows counts))
             (depths (bitcast (reshape (● p depths) (list count)) (Unsigned)))
             (order (● (sort-first-pairs (gather depths (● reaching ids))
                                         (● reaching ids)
                                         (● reaching count)
                                         32)
                       second))
             (sorted-counts (where (● reaching live) (gather counts order) (zeros-like counts)))
             (offsets (exclusive-scan sorted-counts))
             (capacity (● sensor capacity))
             (entries (custom (new Custom
                                (name (label "splat-keys"))
                                (kernels (list (kernel (code splat-keys-shader)
                                                       "emit_keys"
                                                       (list 0 1 2 3 4 5 6)
                                                       (tiles count 256))))
                                (adjoint no-gradient))
                              (list splats radii order offsets (● reaching count))
                              (list (u32-port "keys" capacity) (u32-port "ids" capacity))))
             (asked (+ (narrow offsets 0 (- count 1) 1) (narrow sorted-counts 0 (- count 1) 1)))
             (total (minimum asked (fill (i64->f64 capacity) (list 1) (Unsigned))))
             (by-tile (sort-first-pairs (list-ref entries 0)
                                        (list-ref entries 1)
                                        total
                                        (tile-key-bits sensor)))
             (ranges (only-port (custom (new Custom
                                          (name (label "splat-ranges"))
                                          (kernels (list (kernel (code splat-ranges-shader)
                                                                 "find_ranges"
                                                                 (list 0 1 2)
                                                                 (min (tiles capacity 256)
                                                                      range-groups))))
                                          (adjoint no-gradient))
                                        (list (● by-tile first) total)
                                        (list (u32-port "ranges" (* 2 (tile-count sensor))))))))
        (new Bins
          (ids (● by-tile second))
          (ranges ranges)
          (entries (reshape (convert asked (Float)) (Nil))))))

    ;; Workgroups enough to keep a device busy, each taking entries in
    ;; turn, as the sort's take blocks (radix-sort).
    (define range-groups (→ I64) 4096)

    (define (only-port (views (List View))) (→ View) (list-ref views 0))

    ;; ---- Rasterizing ----

    ;; The image, H x W x 3, of the projected gaussians, the projection it
    ;; was drawn from, whose centers' gradient densification watches, and
    ;; the entries binning asked for, which a host compares with the
    ;; sensor's capacity.
    (record Rendering
      ((image View)
       (projection Projection)
       (entries View)))

    ;; What a rendering is for. One for training keeps each pixel's final
    ;; transmittance and how many entries it went through, which the
    ;; backward pass starts from. One for viewing keeps only the image: its
    ;; blend has neither their buffers nor their stores, and it has no
    ;; gradient.
    (enum Purpose
      (Training)
      (Viewing))

    (define (render (cloud Cloud) (camera View) (sensor Sensor) (purpose Purpose)) (→ Rendering)
      (let* ((p (project cloud camera sensor))
             (splats (concat (list (● p centers) (● p conics) (● p colors) (● p opacities)) 1))
             (bins (binned p splats sensor)))
        (new Rendering
          (image (only-port
                  (rasterized sensor purpose (list (● bins ids) (● bins ranges) splats))))
          (projection p)
          (entries (● bins entries)))))

    (define (rasterized (sensor Sensor) (purpose Purpose) (args (List View))) (→ (List View))
      (custom (forward sensor purpose (list-ref (shape-of (list-ref args 2)) 0))
              args
              (forward-ports sensor purpose)))

    ;; Each gaussian is nine floats to the rasterizer: center x y, conic
    ;; a b c, color r g b and opacity; its gradient has the same layout.

    (define (forward-ports (sensor Sensor) (purpose Purpose)) (→ (List Port))
      (let ((pixels (* (● sensor width) (● sensor height)))
            (image (new Port
                     (name "image")
                     (shape (list (● sensor height) (● sensor width) 3))
                     (etype (Float)))))
        (match purpose
          ((Training)
           (list image
                 (new Port (name "finals") (shape (list pixels)) (etype (Float)))
                 (u32-port "contributed" pixels)))
          ((Viewing) (list image)))))

    ;; The forward pass. Training's adjoint runs the backward pass on the
    ;; forward's own ports, found again by building the same node.
    (define (forward (sensor Sensor) (purpose Purpose) (count I64)) (→ Custom)
      (match purpose
        ((Training)
         (new Custom
           (name (string-append "splat-forward " (constants sensor count)))
           (kernels (list (forward-kernel sensor count splat-forward-state-shader 6)))
           (adjoint (lambda (args outs) (rasterizer-adjoint sensor count args outs)))))
        ((Viewing)
         (new Custom
           (name (string-append "splat-forward for viewing " (constants sensor count)))
           (kernels (list (forward-kernel sensor count kept-nothing 4)))
           (adjoint (lambda (args outs)
                      (panic "splat: a rendering for viewing has no gradient")))))))

    ;; The blend after `keep` is defined, binding the node's first
    ;; `bindings` args and ports: its three args, then its ports.
    (define (forward-kernel (sensor Sensor) (count I64) (keep String) (bindings I64)) (→ Kernel)
      (kernel (string-append (constants sensor count) keep splat-forward-shader)
              "rasterize"
              (iota bindings)
              (tile-count sensor)))

    ;; Viewing's `keep`, which keeps nothing.
    (define kept-nothing (→ String) "fn keep(p: u32, transmittance: f32, last: u32) {}\n")

    (define (rasterizer-adjoint (sensor Sensor)
                                (count I64)
                                (args (List View))
                                (outs (List (Option View))))
      (→ (List (Option View)))
      (let* ((ports (rasterized sensor (Training) args))
             (image-grad (match (list-ref outs 0)
                           ((Some g) g)
                           ((None) (zeros-like (list-ref ports 0)))))
             (grads (only-port (custom (backward sensor count)
                                       (append args
                                               (list (list-ref ports 1)
                                                     (list-ref ports 2)
                                                     image-grad))
                                       (list (new Port
                                               (name "grads")
                                               (shape (list count 9))
                                               (etype (Float))))))))
        (list (None) (None) (Some grads))))

    (define (backward (sensor Sensor) (count I64)) (→ Custom)
      (new Custom
        (name (string-append "splat-backward " (constants sensor count)))
        (kernels (list (kernel (string-append "enable subgroups;\n"
                                              "diagnostic(off, subgroup_uniformity);\n"
                                              (constants sensor count)
                                              splat-backward-shader)
                               "rasterize_backward"
                               (list 0 1 2 3 4 5 6)
                               (tile-count sensor))))
        (adjoint (lambda (args outs)
                   (panic "splat: second derivatives of rasterization are unsupported")))))

    ;; ---- Loss ----

    ;; The structural similarity of two H x W x C images at each pixel and
    ;; channel, through a gaussian window of 11 pixels at sigma 1.5 with
    ;; zeros past the edges, as the reference computes it; fused into a
    ;; custom node (splat-ssim). Symmetry gives either image's gradient
    ;; with the same backward kernel.
    (define (ssim (x View) (y View)) (→ View)
      (unless (and (= (rank x) 3) (equal-lists? (shape-of x) (shape-of y))
                   (same-etype? (etype-of x) (Float)) (same-etype? (etype-of y) (Float)))
        (panic "ssim: expected two floating-point images of the same H x W x C shape"))
      (list-ref (ssim-ports x y) 0))

    ;; The forward node's ports: the map, and three derivatives of it a
    ;; pixel and channel, which its adjoint reads.
    (define (ssim-ports (x View) (y View)) (→ (List View))
      (let ((shape (shape-of x)))
        (custom (new Custom
                  (name (string-append "splat-ssim " (ssim-constants shape)))
                  (kernels (list (kernel (string-append (ssim-constants shape)
                                                        splat-ssim-shader
                                                        splat-ssim-forward-shader)
                                         "ssim_forward"
                                         (list 0 1 2 3)
                                         (ssim-tiles shape))))
                  (adjoint (lambda (args outs) (ssim-adjoint args outs))))
                (list x y)
                (list (new Port (name "map") (shape shape) (etype (Float)))
                      (new Port
                        (name "partials")
                        (shape (append shape (list 3)))
                        (etype (Float)))))))

    (define (ssim-adjoint (args (List View)) (outs (List (Option View)))) (→ (List (Option View)))
      (match (list-ref outs 0)
        ((Some g)
         (let ((x (list-ref args 0)) (y (list-ref args 1)))
           (list (Some (ssim-gradient x y g)) (Some (ssim-gradient y x g)))))
        ((None) (list (None) (None)))))

    (define (ssim-gradient (x View) (y View) (g View)) (→ View)
      (let* ((shape (shape-of x))
             (backward (new Custom
                         (name (string-append "splat-ssim-backward " (ssim-constants shape)))
                         (kernels (list (kernel (string-append (ssim-constants shape)
                                                               splat-ssim-shader
                                                               splat-ssim-backward-shader)
                                                "ssim_backward"
                                                (list 0 1 2 3 4)
                                                (ssim-tiles shape))))
                         (adjoint (lambda (args outs)
                                    (panic "ssim: second derivatives are unsupported"))))))
        (only-port (custom backward
                           (list x y (list-ref (ssim-ports x y) 1) g)
                           (list (new Port (name "grad") (shape shape) (etype (Float))))))))

    (define (ssim-tiles (shape (List I64))) (→ I64)
      (* (tiles (list-ref shape 0) 16) (tiles (list-ref shape 1) 16)))

    (define (ssim-constants (shape (List I64))) (→ String)
      (string-append "const HEIGHT = " (repr (list-ref shape 0)) "u;\n"
                     "const WIDTH = " (repr (list-ref shape 1)) "u;\n"
                     "const CHANNELS = " (repr (list-ref shape 2)) "u;\n"
                     "const TILES_X = " (repr (tiles (list-ref shape 1) 16)) "u;\n"
                     "const TILES_Y = " (repr (tiles (list-ref shape 0) 16)) "u;\n"
                     "var<private> WEIGHTS: array<f32, 11> = array<f32, 11>("
                     (string-join (map f64->string ssim-weights) ", ")
                     ");\n"))

    (define ssim-weights
      (→ (List F64))
      (let* ((raw (map (lambda (k) (exp (/ (negate (square-f (i64->f64 (- k 5)))) 4.5))) (iota 11)))
             (total (fold-left + 0.0 raw)))
        (map (lambda (w) (/ w total)) raw)))

    (define (square-f (x F64)) (→ F64) (* x x))

    ;; (1 - lambda) L1 + lambda (1 - SSIM), the reference's loss.
    (define (photometric-loss (image View) (target View) (lambda-ssim F64)) (→ View)
      (+ (* (scalar (- 1.0 lambda-ssim)) (mean (absolute (- image target))))
         (* (scalar lambda-ssim) (- (scalar 1.0) (mean (ssim image target))))))

    ;; An H x W x 3 image of floats from RGBA8 texels, a u32 each, in rows
    ;; `pitch` texels apart, as a copy from a texture lays them out.
    (define (rgba8-image (texels View) (width I64)) (→ View)
      (let ((words (narrow texels 1 0 width)))
        (stack (map (lambda (k)
                      (/ (convert (bit-and-shifted words (* 8 k)) (Float)) (scalar 255.0)))
                    (iota 3))
               2)))

    (define (bit-and-shifted (words View) (shift I64)) (→ View)
      (binary (Bit-And)
              (binary (Shift-Right) words (fill (i64->f64 shift) (Nil) (Unsigned)))
              (fill 255.0 (Nil) (Unsigned))))

    ;; ---- Fitting ----

    ;; Fitting a cloud of gaussians to photographs, as 3D Gaussian Splatting
    ;; trains (Kerbl et al., 2023), as three tensor graphs a host lowers once
    ;; for a capacity of gaussians and runs on one set of params:
    ;;
    ;; - `training-step`: render from the camera param, the loss against the
    ;;   target param's photograph, Adam's step on every param, and the
    ;;   statistics densification decides by;
    ;; - `densification`: clone the small gaussians and split the large ones
    ;;   whose screen-space gradient is large, prune the transparent and the
    ;;   huge, and lay the cloud out again, kept rows first;
    ;; - `opacity-reset`: every opacity brought down to 0.01.
    ;;
    ;; Every row of every param is a gaussian; `live` says which are drawn, so
    ;; a cloud grows within its capacity. The schedule, when each runs and the
    ;; rates, is the host's; `rate-of-means` is the reference's for centers.

    ;; ---- Statistics ----

    ;; What densification decides by, a row a gaussian: the sum of its
    ;; screen-space gradient's length over the views that drew it, and how
    ;; many did.
    (record Stats
      ((sums View)
       (seen View)))

    (define (stats-params (count I64)) (→ Stats)
      (new Stats
        (sums (param "gradient-sums" (list count 1) (Float)))
        (seen (param "views-seen" (list count 1) (Float)))))

    (define (rows-of (view View)) (→ I64) (list-ref (shape-of view) 0))

    ;; ---- Training ----

    ;; Texels a row of a photograph copied from a texture takes: its bytes
    ;; rounded up to 256, as a copy lays rows out.
    (define (texel-pitch (width I64)) (→ I64) (* 64 (tiles (* 4 width) 256)))

    ;; The loss, the image and the entries binned as sinks; Adam's
    ;; updates of the cloud, at the reference's rates, the centers' at the
    ;; param `rate`; and the statistics. The target param holds RGBA8
    ;; texels in rows of `texel-pitch`. A gaussian's screen-space gradient
    ;; is taken as the reference takes it, in units of half the image.
    (define (training-step (cloud Cloud) (sensor Sensor))
      (→ (Pair (List View) (List (Pair View View))))
      (let* ((width (● sensor width))
             (height (● sensor height))
             (target
              (rgba8-image (param "target" (list height (texel-pitch width)) (Unsigned)) width))
             (drawn (render cloud (camera-param) sensor (Training)))
             (loss (photometric-loss (● drawn image) target 0.2))
             (p (● drawn projection))
             (grads (grad loss (append (cloud-views cloud) (list (● p centers)))))
             (screen (list-ref grads 8))
             (spread (sqrt (+ (square (* (column screen 0) (scalar (* 0.5 (i64->f64 width)))))
                              (square (* (column screen 1) (scalar (* 0.5 (i64->f64 height))))))))
             (visible (greater (● p radii) (scalar 0.0)))
             (stats (stats-params (rows-of (● cloud means)))))
        (Pair (list loss (● drawn image) (● drawn entries))
              (append (adam-updates "adam" (adam 0.9 0.999 1e-15) (trained cloud (take grads 8)))
                      (list
                       (Pair (● stats sums) (+ (● stats sums) (* spread visible)))
                       (Pair (● stats seen) (+ (● stats seen) visible)))))))

    ;; Each trained param with its gradient and rate.
    (define (trained (cloud Cloud) (grads (List View))) (→ (List Trained))
      (map (lambda (pair)
             (new Trained
               (param (● (● pair first) first))
               (grad (● pair second))
               (rate (● (● pair first) second))))
           (zip (zip (cloud-views cloud)
                     (list (param "rate" (list 1) (Float))
                           (scalar 0.005)
                           (scalar 0.001)
                           (scalar 0.025)
                           (scalar 0.0025)
                           (scalar 0.000125)
                           (scalar 0.000125)
                           (scalar 0.000125)))
                grads)))

    ;; The centers' rate at `step` of `steps`, falling exponentially from
    ;; 1.6e-4 to 1.6e-6 times the scene's extent.
    (define (rate-of-means (step I64) (steps I64) (extent F64)) (→ F64)
      (let ((t (min 1.0 (/ (i64->f64 step) (i64->f64 steps)))))
        (exp (+ (* (- 1.0 t) (log (* 0.00016 extent))) (* t (log (* 0.0000016 extent)))))))

    ;; ---- Densifying ----

    ;; The reference's decisions, a 0 or 1 a row: a live gaussian whose
    ;; mean screen-space gradient reaches 2e-4 is cloned when its largest
    ;; scale is within 1% of the scene's extent and split otherwise;
    ;; one is pruned when its opacity is under 0.005, and, once the param
    ;; `prune-big` is 1, when its scale passes a tenth of the extent. A
    ;; split one leaves its two children in its place. The paper also
    ;; prunes a gaussian drawn more than 20 pixels across, but its code
    ;; clears the radii it tests before testing them, so it never does,
    ;; and neither does gsplat by default; nor does this.
    ;;
    ;; The reference's cloud has no capacity; this one's does. Rows clone
    ;; and split in order while what they add fits in the room the rows
    ;; that stay leave, and the rest wait for a roomier program, so a full
    ;; cloud never drops a split gaussian's children.
    (record Decisions
      ((keep View)
       (clone View)
       (split View)))

    (define (decisions (cloud Cloud) (stats Stats)) (→ Decisions)
      (let* ((extent (param "extent" (list 1) (Float)))
             (one (scalar 1.0))
             (gradient (/ (● stats sums) (maximum (● stats seen) one)))
             (largest (amax (tensor-exp (● cloud scales)) (list 1)))
             (dense (* (● cloud live) (greater-equal gradient (scalar 0.0002))))
             (faint (less (sigmoid (● cloud opacities)) (scalar 0.005)))
             (huge
              (* (param "prune-big" (list 1) (Float)) (greater largest (* (scalar 0.1) extent))))
             (small (less-equal largest (* (scalar 0.01) extent)))
             (staying (* (* (● cloud live) (- one faint)) (- one huge)))
             (clone (* (* dense small) (- one faint)))
             (split (* (* dense (- one small)) (- one faint)))
             (fits (within-room (+ clone (* split (+ one huge))) staying))
             (split-fitting (* split fits)))
        (new Decisions
          (keep (* staying (- one split-fitting)))
          (clone (* clone fits))
          (split split-fitting))))

    ;; 1 for each row whose `adds`, the rows its densifying adds to those
    ;; `staying`, fit beside the adds of the rows before it. A split one
    ;; adds one, its two children for itself, or two when it is pruned as
    ;; huge, since its children are not.
    (define (within-room (adds View) (staying View)) (→ View)
      (let* ((count (rows-of adds))
             (before (reshape (convert (exclusive-scan (words adds)) (Float)) (list count 1)))
             (room (- (scalar (i64->f64 count)) (sum-all staying))))
        (less-equal (+ before adds) room)))

    (define (words (mask View)) (→ View) (convert (reshape mask (list (rows-of mask))) (Unsigned)))

    ;; For each slot of the new layout, the row it comes from and how: 1
    ;; kept, 2 cloned or a split's first child, 3 a split's second, 0 for
    ;; none (splat-place).
    (define (placement (d Decisions)) (→ (Pair View View))
      (let* ((count (rows-of (● d keep)))
             (keep (words (● d keep)))
             (fresh (words (+ (● d clone) (* (scalar 2.0) (● d split)))))
             (c (new Custom
                  (name (string-append "splat-place " (repr count)))
                  (kernels (list (new Kernel
                                   (code (string-append "const CAPACITY = "
                                                        (repr count)
                                                        "u;\n"
                                                        splat-place-shader))
                                   (entry "place_rows")
                                   (bindings (list 0 1 2 3 4 5))
                                   (workgroups (tiles count 256)))))
                  (adjoint (lambda (args outs) (map (lambda (_) (None)) args)))))
             (ports (custom c
                            (list keep fresh (exclusive-scan keep) (exclusive-scan fresh))
                            (list
                             (new Port (name "sources") (shape (list count)) (etype (Unsigned)))
                             (new Port (name "kinds") (shape (list count)) (etype (Unsigned)))))))
        (Pair (list-ref ports 0) (list-ref ports 1))))

    ;; Six standard normal numbers a row, from the param `seed`.
    (define (normals (count I64)) (→ View)
      (list-ref (custom (new Custom
                          (name (string-append "splat-normals " (repr count)))
                          (kernels (list (new Kernel
                                           (code (string-append "const COUNT = "
                                                                (repr count)
                                                                "u;\n"
                                                                splat-normals-shader))
                                           (entry "sample_normals")
                                           (bindings (list 0 1))
                                           (workgroups (tiles (* 3 count) 256)))))
                          (adjoint (lambda (args outs) (list (None)))))
                        (list (param "seed" (list 1) (Unsigned)))
                        (list (new Port (name "normals") (shape (list count 6)) (etype (Float)))))
                0))

    ;; Every param, moment and mask laid out again, and the statistics
    ;; cleared; and how many gaussians are live after. A split's children take its center plus a sample of the
    ;; gaussian itself, R (s n), and its scale over 1.6; the rest of a new
    ;; gaussian is its parent's and its moments start at zero, as the
    ;; reference's do.
    (define (densification (cloud Cloud) (stats Stats)) (→ (Pair (List (Pair View View)) View))
      (let* ((d (decisions cloud stats))
             (placed (placement d))
             (sources (● placed first))
             (kinds (● placed second))
             (is (lambda (k)
                   (reshape (convert (equal kinds (fill (i64->f64 k) (Nil) (Unsigned))) (Float))
                            (list (rows-of kinds) 1))))
             (laid (lambda (kept first second)
                     (let ((zero (zeros-like kept)))
                       (where (mask-for (is 1) kept)
                              (gather kept sources)
                              (where (mask-for (is 2) kept)
                                     (gather first sources)
                                     (where (mask-for (is 3) kept)
                                            (gather second sources)
                                            zero))))))
             (children (child-means cloud (normals (rows-of (● cloud means)))))
             (split (● d split))
             (parent (lambda (view) (laid view view view)))
             (moment (lambda (view) (laid view (zeros-like view) (zeros-like view))))
             (live (maximum (is 1) (maximum (is 2) (is 3)))))
        (Pair (concatenate
               (list (list (Pair (● cloud means) (laid (● cloud means)
                                                       (where split
                                                              (● children first)
                                                              (● cloud means))
                                                       (● children second)))
                           (Pair (● cloud scales)
                                 (let ((smaller (- (● cloud scales) (scalar (log 1.6)))))
                                   (laid (● cloud scales)
                                         (where split smaller (● cloud scales))
                                         smaller)))
                           (Pair (● cloud live) live))
                     (map (lambda (view) (Pair view (parent view)))
                          (list-tail (cloud-views cloud) 2))
                     (concatenate (map (lambda (view)
                                         (let ((names (moment-names "adam" view)))
                                           (list (moment-update
                                                  (param (● names first) (shape-of view) (Float))
                                                  moment)
                                                 (moment-update
                                                  (param (● names second) (shape-of view) (Float))
                                                  moment))))
                                       (cloud-views cloud)))
                     (map (lambda (view) (Pair view (zeros-like view)))
                          (list (● stats sums) (● stats seen))))) (sum-all live))))

    (define (moment-update (view View) (laid (Fn View → View))) (→ (Pair View View))
      (Pair view (laid view)))

    ;; A row mask of shape (n, 1) seen in a param's shape.
    (define (mask-for (mask View) (like View)) (→ View)
      (broadcast-to
       (reshape mask (Cons (rows-of mask) (map (lambda (_) 1) (list-tail (shape-of like) 1))))
       (shape-of like)))

    ;; Each gaussian's two children's centers: its own plus R (s n) for
    ;; two samples n of the standard normal.
    (define (child-means (cloud Cloud) (n View)) (→ (Pair View View))
      (let* ((raw (● cloud rotations))
             (rotation (rotation-matrices (normalized-rows raw)))
             (scale (tensor-exp (● cloud scales)))
             (count (rows-of raw))
             (child (lambda (k)
                      (+ (● cloud means)
                         (reshape (matmul rotation (unsqueeze (* scale (narrow n 1 (* 3 k) 3)) 2))
                                  (list count 3))))))
        (Pair (child 0) (child 1))))

    ;; ---- Resetting ----

    ;; Every opacity brought down to 0.01, and its moments cleared, as the
    ;; reference does every 3,000 steps.
    (define (opacity-reset (cloud Cloud)) (→ (List (Pair View View)))
      (let* ((opacities (● cloud opacities))
             (names (moment-names "adam" opacities)))
        (list (Pair opacities (minimum opacities (scalar (log (/ 0.01 0.99)))))
              (Pair (param (● names first) (shape-of opacities) (Float)) (zeros-like opacities))
              (Pair (param (● names second) (shape-of opacities) (Float)) (zeros-like opacities)))))

    ;; ---- Starting ----

    ;; The mean squared distance from each of `points`, (n, 3), to its
    ;; three nearest others (splat-knn), which sizes the gaussians a cloud
    ;; starts with.
    (define (nearest-distances (points View)) (→ View)
      (let ((count (rows-of points)))
        (list-ref (custom (new Custom
                            (name (string-append "splat-knn " (repr count)))
                            (kernels (list (new Kernel
                                             (code (string-append "const COUNT = "
                                                                  (repr count)
                                                                  "u;\n"
                                                                  splat-knn-shader))
                                             (entry "nearest_three")
                                             (bindings (list 0 1))
                                             (workgroups (tiles count 256)))))
                            (adjoint (lambda (args outs) (list (None)))))
                          (list points)
                          (list (new Port (name "distances") (shape (list count)) (etype (Float)))))
                  0)))

    ;; ---- Viewing as training draws ----

    ;; Splats drawn by the renderer training descends through, instead of as
    ;; quads: (snail shell graphics splat-train)'s graph rendered for viewing,
    ;; lowered to a program that reads a `Splats`'s own buffers, so writing a
    ;; cloud or transforms to the splats changes what both draw. A frame, in
    ;; the caller's passes:
    ;;
    ;;   (write-view-camera gpu view camera)          ; the quad path's camera
    ;;   (let ((pass (begin-compute-pass gpu encoder)))
    ;;     (encode-splat-view gpu pass view)          ; project, bin, blend
    ;;     (end-compute-pass gpu pass))
    ;;   (let ((pass (begin-render-pass gpu encoder ...)))
    ;;     (present-splat-view gpu pass view)         ; the image onto the target
    ;;     (end-pass gpu pass))
    ;;
    ;; The blend is training's: front to back in 16x16 tiles, in floats,
    ;; stopping where a pixel's transmittance would fall under 1e-4, over
    ;; black. The quads blend back to front in the target's precision, over
    ;; what the pass cleared to. Both clamp alpha to 0.99 and skip what is
    ;; under 1/255, and both cull a gaussian under 1/255 opacity whole. The
    ;; target's size and the tile entries binning holds are fixed when the
    ;; view is made: entries past them are dropped.

    ;; ---- The splats as params ----

    ;; A `Splats`'s buffers as params: each gaussian's record, `Gaussian`,
    ;; a row of 32-bit words; its coefficients' words, f16s two to a word
    ;; (`harmonic-words`); and the transforms table, a column-major 4x4
    ;; matrix a row.
    (record Viewed-Params
      ((gaussians View)
       (harmonics View)
       (transforms View)))

    (define (viewed-params (splats Splats)) (→ Viewed-Params)
      (new Viewed-Params
        (gaussians (param "gaussians"
                          (list (● splats capacity) (quotient (stride gaussian-shape) 4))
                          (Unsigned)))
        (harmonics (param "harmonics" (list (● splats capacity) harmonic-words) (Unsigned)))
        (transforms (param "transforms" (list (● splats transform-capacity) 16) (Float)))))

    ;; The params given the splats' own buffers.
    (define (given-splats (splats Splats) (p Viewed-Params)) (→ Given)
      (bound (bound (bound nothing-given (● p gaussians) (● splats gaussians))
                    (● p harmonics)
                    (● splats harmonics))
             (● p transforms)
             (● splats transforms)))

    ;; The params as the training renderer's cloud. Each record is narrowed
    ;; to its fields where its layout puts them: its center's floats from
    ;; their words, its f16s unpacked. Its activated scale and opacity are
    ;; taken back to the logarithm and the logit the renderer activates,
    ;; kept off 0 and 1, where those are infinite. A gaussian under 1/255
    ;; opacity is not live, as the quads cull it, and every degree shades:
    ;; a cloud of a lower degree has zeros above it.
    (define (viewed-cloud (p Viewed-Params)) (→ Cloud)
      (let* ((g (● p gaussians))
             (h (● p harmonics))
             (field (lambda (name size) (narrow g 1 (gaussian-word name) size)))
             (size (halves (field "scale-opacity" 2)))
             (alpha (narrow size 1 3 1))
             (opacity (minimum (maximum alpha (scalar 1e-7)) (scalar 0.9999999))))
        (new Cloud
          (means (bitcast (field "position" 3) (Float)))
          (scales (tensor-log (maximum (narrow size 1 0 3) (scalar 1e-30))))
          (rotations (halves (field "rotation" 2)))
          (opacities (tensor-log (/ opacity (- (scalar 1.0) opacity))))
          (dc (degree-colors h 0))
          (degree1 (degree-colors h 1))
          (degree2 (degree-colors h 2))
          (degree3 (degree-colors h 3))
          (live (greater-equal alpha (scalar (/ 1.0 255.0))))
          (degrees (fill 1.0 (list 3) (Float)))
          (placement (Some (placement-of (● p transforms)
                                         (field "transform" 1)))))))

    ;; Degree d's 2d + 1 colors of each gaussian, unpacked from the words
    ;; they alone hold: those from half `harmonic-half` of its first color,
    ;; and the padding half with them.
    (define (degree-colors (h View) (d I64)) (→ View)
      (let ((colors (+ (* 2 d) 1)) (first (quotient (harmonic-half (* d d)) 2)))
        (reshape (narrow (halves (narrow h 1 first (quotient (+ (* 3 colors) 1) 2)))
                         1
                         0
                         (* 3 colors))
                 (list (list-ref (shape-of h) 0) colors 3))))

    ;; ---- View placement ----

    ;; Each gaussian placed by its row of the transforms table. A row's
    ;; matrix is column-major, so its linear part is the first three
    ;; columns' first three floats, transposed to rows, and its offset is
    ;; the fourth column's. The unmapping's rows are the cross products of
    ;; the linear part's columns, its cofactors, signed by its determinant,
    ;; as the quads' projection carries a direction back. The table's rows
    ;; are worked out first, then each gaussian gathers its own.
    (define (placement-of (transforms View) (rows View)) (→ Placement)
      (let* ((n (list-ref (shape-of transforms) 0))
             (m (reshape transforms (list n 4 4)))
             (column (lambda (c) (reshape (narrow (narrow m 1 c 1) 2 0 3) (list n 3))))
             (cofactors (concat (list (cross (column 1) (column 2))
                                      (cross (column 2) (column 0))
                                      (cross (column 0) (column 1)))
                                1))
             (determinant (sum (* (column 0) (narrow cofactors 1 0 3)) (list 1)))
             (sign (- (scalar 1.0) (* (scalar 2.0) (less determinant (scalar 0.0))))))
        (new Placement
          (linear (gather (transpose (narrow (narrow m 1 0 3) 2 0 3)) rows))
          (offset (gather (column 3) rows))
          (unmapping (gather (* (reshape sign (list n 1 1)) (reshape cofactors (list n 3 3)))
                             rows)))))

    ;; Each row's cross product, n x 3 by n x 3.
    (define (cross (a View) (b View)) (→ View)
      (let ((at (lambda (v k) (narrow v 1 k 1))))
        (concat (list (- (* (at a 1) (at b 2)) (* (at a 2) (at b 1)))
                      (- (* (at a 2) (at b 0)) (* (at a 0) (at b 2)))
                      (- (* (at a 0) (at b 1)) (* (at a 1) (at b 0))))
                1)))

    ;; ---- View cameras ----

    ;; The quad path's camera in COLMAP's convention, as the training
    ;; renderer takes it: the view's rows are right, up and backward, so
    ;; COLMAP's, right, down and forward, are the first and the other two
    ;; negated, and so are the translation's; the focal lengths are the
    ;; same, and the principal point is the target's center.
    (define (colmap-camera (camera Splat-Camera)) (→ (List F32))
      (let* ((v (● camera view))
             (row (lambda (i)
                    (map (lambda (c) (signed i (component c i))) (list (● v x) (● v y) (● v z))))))
        (concatenate (list (row 0)
                           (row 1)
                           (row 2)
                           (map (lambda (i) (signed i (component (● v w) i))) (iota 3))
                           (list (● camera focal x)
                                 (● camera focal y)
                                 (/ (● camera viewport x) 2.0)
                                 (/ (● camera viewport y) 2.0))))))

    (define (component (v Vec4f) (i I64)) (→ F32)
      (cond ((= i 0) (● v x))
            ((= i 1) (● v y))
            (else (● v z))))

    (define (signed (i I64) (x F32)) (→ F32)
      (if (= i 0) x (- 0.0 x)))

    ;; ---- The view ----

    ;; The lowered render, whose sinks are the image and how many tile
    ;; entries binning asked for; the target's size; and the triangle that
    ;; presents the image: its shader, pipeline and bind group.
    (record Splat-View
      ((program Program)
       (width I64)
       (height I64)
       (present-module Gpu-Shader-Module)
       (present-pipeline Gpu-Render-Pipeline)
       (present-group Gpu-Bind-Group)))

    ;; The splats as the training renderer sees them, onto a target of
    ;; `format`, `width` by `height` pixels, binning at most `entries`
    ;; tile entries. The program is given the splats' gaussians,
    ;; coefficients and transforms, and makes the rest.
    (define (make-splat-view (gpu G) (splats Splats)
                             (format Texture-Format)
                             (width I64)
                             (height I64)
                             (entries I64))
      (→ Splat-View) (∀ (G)) (⊨ (Gpu G))
      (let* ((p (viewed-params splats))
             (sensor (new Sensor (width width) (height height) (capacity entries)))
             (drawn (render (viewed-cloud p) (camera-param) sensor (Viewing)))
             (program (lower-with gpu "splat view"
                                  (fuse (list (● drawn image) (● drawn entries)))
                                  (Nil)
                                  (given-splats splats p)))
             (module (present-module-of gpu width)))
        (presenting gpu program sensor module (present-pipeline-of gpu module format))))

    (define (presenting (gpu G) (program Program)
                        (sensor Sensor)
                        (module Gpu-Shader-Module)
                        (pipeline Gpu-Render-Pipeline))
      (→ Splat-View) (∀ (G)) (⊨ (Gpu G))
      (new Splat-View
        (program program)
        (width (● sensor width))
        (height (● sensor height))
        (present-module module)
        (present-pipeline pipeline)
        (present-group (create-bind-group gpu
                                          (new Bind-Group-Descriptor
                                            (label "splat/present")
                                            (pipeline (Render-Pipeline pipeline))
                                            (group 0)
                                            (entries (list (Buffer-Entry 0
                                                                         (sink-buffer program 0)
                                                                         0
                                                                         0))))))))

    (define (present-module-of (gpu G) (width I64)) (→ Gpu-Shader-Module) (∀ (G)) (⊨ (Gpu G))
      (create-shader-module gpu
                            (new Shader-Module-Descriptor
                              (label "splat/present")
                              (code (string-append "const WIDTH = "
                                                   (repr width)
                                                   "u;\n"
                                                   splat-present-shader)))))

    (define (present-pipeline-of (gpu G) (module Gpu-Shader-Module) (format Texture-Format))
      (→ Gpu-Render-Pipeline) (∀ (G)) (⊨ (Gpu G))
      (create-render-pipeline gpu
                              (new Render-Pipeline-Descriptor
                                (label "splat/present")
                                (module module)
                                (vertex-entry "present_vertex")
                                (buffers (Nil))
                                (fragment (Some (new Fragment-State
                                                  (entry "present_fragment")
                                                  (targets
                                                   (list (Some (new Color-Target
                                                                 (format format)
                                                                 (blend (None)))))))))
                                (topology (Triangle-List))
                                (cull (Cull-None))
                                (depth (None)))))

    ;; ---- A frame ----

    ;; The camera the next frame is seen from.
    (define (write-view-camera (gpu G) (view Splat-View) (camera Splat-Camera))
      (→ Unit)
      (∀ (G))
      (⊨ (Gpu G))
      (write-param gpu (● view program) "camera" (pack (shape) (colmap-camera camera))))

    ;; Projecting, binning and blending, into the caller's compute pass.
    (define (encode-splat-view (gpu G) (pass Gpu-Compute-Pass) (view Splat-View))
      (→ Unit)
      (∀ (G))
      (⊨ (Gpu G))
      (encode-steps gpu pass (● view program)))

    ;; How many tile entries the last frame's binning asked for, which past
    ;; the view's room for them dropped the rest.
    (define (view-entries (gpu G) (view Splat-View)) (→ I64) (∀ (G)) (⊨ (Gpu G))
      (f64->i64 (array-ref (bytes->values (read-sink gpu (● view program) 1) (Float)) 0)))

    ;; The image blended, covering the caller's render pass's target.
    (define (present-splat-view (gpu G) (pass Gpu-Render-Pass) (view Splat-View))
      (→ Unit)
      (∀ (G))
      (⊨ (Gpu G))
      (set-pipeline gpu pass (● view present-pipeline))
      (set-bind-group gpu pass 0 (● view present-group))
      (draw gpu pass 3 1 0 0))

    ;; What the view made goes at the next submit; the splats' buffers stay.
    (define (release-splat-view (gpu G) (view Splat-View)) (→ Unit) (∀ (G)) (⊨ (Gpu G))
      (release-program gpu (● view program))
      (for-each (lambda (object) (destroy gpu object))
                (list (Bind-Group-Object (● view present-group))
                      (Pipeline-Object (● view present-pipeline))
                      (Module-Object (● view present-module)))))

    ;; ---- COLMAP reconstructions ----

    ;; COLMAP's sparse reconstructions, the binary files `cameras.bin`,
    ;; `images.bin` and `points3D.bin` that structure from motion leaves and
    ;; 3D Gaussian Splatting trains from: each camera's intrinsics, each
    ;; image's pose and file name, and each point's position and color.
    ;; Every number is little-endian.
    ;;
    ;;   (read-cameras bytes)   ; (Ok (list camera ...)) or why not
    ;;
    ;; A pose maps the world into the camera, x_camera = R x_world + t, R
    ;; from the quaternion w x y z; the camera looks down +z with +y down its
    ;; image. Only the undistorted models training draws through are read:
    ;; SIMPLE_PINHOLE and PINHOLE.

    ;; ---- Records ----

    ;; A camera's pixels and its pinhole: focal lengths and principal
    ;; point in pixels, pixel (x, y) centered at (x + 0.5, y + 0.5).
    (record Colmap-Camera
      ((id I64)
       (width I64)
       (height I64)
       (fx F64)
       (fy F64)
       (cx F64)
       (cy F64)))

    ;; An image's pose, its rotation w x y z and translation, the camera
    ;; it was taken with, and its file's name.
    (record Colmap-Image
      ((id I64)
       (rotation (List F64))
       (translation (List F64))
       (camera I64)
       (name String)))

    (record Colmap-Point
      ((position (List F64))
       (color (List F64))))

    ;; ---- Numbers ----

    (define (byte-at (bytes Bytes) (at I64)) (→ I64) (i32->i64 (u8->i32 (array-ref bytes at))))

    ;; `count` bytes from `at`, little-endian, as one integer.
    (define (integer-at (bytes Bytes) (at I64) (count I64)) (→ I64)
      (fold-left (lambda (value k) (i64-or (i64-shift-left value 8) (byte-at bytes (+ at k))))
                 0
                 (reverse (iota count))))

    (define (i32-at (bytes Bytes) (at I64)) (→ I64)
      (let ((word (integer-at bytes at 4))) (if (>= word 2147483648) (- word 4294967296) word)))

    (define (f64-at (bytes Bytes) (at I64)) (→ F64) (bits->f64 (integer-at bytes at 8)))

    (define (f64s-at (bytes Bytes) (at I64) (count I64)) (→ (List F64))
      (map (lambda (k) (f64-at bytes (+ at (* 8 k)))) (iota count)))

    (define (fits? (bytes Bytes) (at I64) (count I64))
      (→ Bool)
      (<= (+ at count) (array-length bytes)))

    ;; Records read one after another from `at`: `one` answers a record
    ;; and where the next starts, or why it cannot.
    (define (records (bytes Bytes) (file String) (one (Fn I64 → (Result (Pair T I64) String))))
      (→ (Result (List T) String))
      (∀ (T))
      (if (fits? bytes 0 8)
          (records-from one (integer-at bytes 0 8) 8 (Nil))
          (Err (string-append file ": too short for its count"))))

    (define (records-from (one (Fn I64 → (Result (Pair T I64) String)))
                          (left I64)
                          (at I64)
                          (read (List T)))
      (→ (Result (List T) String))
      (∀ (T))
      (if (= left 0)
          (Ok (reverse read))
          (match (one at)
            ((Ok pair) (records-from one (- left 1) (● pair second) (Cons (● pair first) read)))
            ((Err why) (Err why)))))

    ;; ---- COLMAP cameras ----

    ;; id, model, width and height, then the model's parameters.
    (define (read-cameras (bytes Bytes)) (→ (Result (List Colmap-Camera) String))
      (records bytes "cameras.bin" (lambda (at) (camera-at bytes at))))

    (define (camera-at (bytes Bytes) (at I64)) (→ (Result (Pair Colmap-Camera I64) String))
      (if (not (fits? bytes at 24))
          (Err "cameras.bin: truncated")
          (let ((model (i32-at bytes (+ at 4))))
            (match model
              (0 (pinhole bytes
                          at
                          3
                          (lambda (p)
                            (list (list-ref p 0) (list-ref p 0) (list-ref p 1) (list-ref p 2)))))
              (1 (pinhole bytes at 4 (lambda (p) p)))
              (_ (Err (string-append "cameras.bin: camera model "
                                     (repr model)
                                     " is not a pinhole; undistort the images first")))))))

    ;; A pinhole's `count` parameters, as fx fy cx cy.
    (define (pinhole (bytes Bytes) (at I64) (count I64) (focal (Fn (List F64) → (List F64))))
      (→ (Result (Pair Colmap-Camera I64) String))
      (if (not (fits? bytes (+ at 24) (* 8 count)))
          (Err "cameras.bin: truncated")
          (let ((p (focal (f64s-at bytes (+ at 24) count))))
            (Ok (Pair (new Colmap-Camera
                        (id (i32-at bytes at))
                        (width (integer-at bytes (+ at 8) 8))
                        (height (integer-at bytes (+ at 16) 8))
                        (fx (list-ref p 0))
                        (fy (list-ref p 1))
                        (cx (list-ref p 2))
                        (cy (list-ref p 3))) (+ at (+ 24 (* 8 count))))))))

    ;; ---- Images ----

    ;; id, rotation, translation, camera id, a name ended by a 0 byte, and
    ;; the image's 2D points, 24 bytes each, which training does not use.
    (define (read-images (bytes Bytes)) (→ (Result (List Colmap-Image) String))
      (records bytes "images.bin" (lambda (at) (image-at bytes at))))

    (define (image-at (bytes Bytes) (at I64)) (→ (Result (Pair Colmap-Image I64) String))
      (match (if (fits? bytes at 64) (name-end bytes (+ at 64)) (None))
        ((Some end)
         (if (not (fits? bytes (+ end 1) 8))
             (Err "images.bin: truncated")
             (let ((next (+ (+ end 9) (* 24 (integer-at bytes (+ end 1) 8)))))
               (if (> next (array-length bytes))
                   (Err "images.bin: truncated")
                   (Ok (Pair (new Colmap-Image
                               (id (i32-at bytes at))
                               (rotation (f64s-at bytes (+ at 4) 4))
                               (translation (f64s-at bytes (+ at 36) 3))
                               (camera (i32-at bytes (+ at 60)))
                               (name (list->string (map (lambda (k)
                                                          (integer->char
                                                           (byte-at bytes (+ (+ at 64) k))))
                                                        (iota (- end (+ at 64))))))) next))))))
        ((None) (Err "images.bin: truncated"))))

    ;; Where the 0 byte ending a name from `at` is.
    (define (name-end (bytes Bytes) (at I64)) (→ (Option I64))
      (cond ((not (fits? bytes at 1)) (None))
            ((= (byte-at bytes at) 0) (Some at))
            (else (name-end bytes (+ at 1)))))

    ;; R's rows from a pose's quaternion w x y z, as COLMAP's qvec2rotmat.
    (define (image-rotation (image Colmap-Image)) (→ (List F64))
      (let* ((q (● image rotation))
             (w (list-ref q 0))
             (x (list-ref q 1))
             (y (list-ref q 2))
             (z (list-ref q 3)))
        (list (- 1.0 (* 2.0 (+ (* y y) (* z z))))
              (* 2.0 (- (* x y) (* w z)))
              (* 2.0 (+ (* z x) (* w y)))
              (* 2.0 (+ (* x y) (* w z)))
              (- 1.0 (* 2.0 (+ (* x x) (* z z))))
              (* 2.0 (- (* y z) (* w x)))
              (* 2.0 (- (* z x) (* w y)))
              (* 2.0 (+ (* y z) (* w x)))
              (- 1.0 (* 2.0 (+ (* x x) (* y y)))))))

    ;; Where a pose's camera stands: -R^T t.
    (define (image-center (image Colmap-Image)) (→ (List F64))
      (let ((r (image-rotation image)) (t (● image translation)))
        (map (lambda (j)
               (negate (fold-left +
                                  0.0
                                  (map (lambda (i) (* (list-ref r (+ (* 3 i) j)) (list-ref t i)))
                                       (iota 3)))))
             (iota 3))))

    ;; Which way is up among poses, a reconstruction's frame having no up
    ;; of its own: the mean of what the cameras call up, each the opposite
    ;; of its rotation's second row, since a camera's y runs down; and the
    ;; frame's own -y for no poses, or for poses that agree on none.
    (define (poses-up (images (List Colmap-Image))) (→ (List F64))
      (let* ((downs (map (lambda (image) (take (list-tail (image-rotation image) 3) 3)) images))
             (sum (map (lambda (axis)
                         (fold-left - 0.0 (map (lambda (down) (list-ref down axis)) downs)))
                       (iota 3)))
             (norm (sqrt (fold-left + 0.0 (map (lambda (x) (* x x)) sum)))))
        (if (< norm 1e-9) (list 0.0 -1.0 0.0) (map (lambda (x) (/ x norm)) sum))))

    ;; The camera as it took photographs `width` by `height`: a dataset
    ;; often keeps its photographs smaller than the camera took them. A
    ;; smaller copy spans the whole frame, each side rounded to whole pixels
    ;; on its own, as Mip-NeRF 360's 4946 by 3286 become 1237 by 822, so the
    ;; pinhole is scaled across as their width is and down as their height
    ;; is. Scaled down as their width is, the camera would put bicycle's
    ;; views up to a sixth of a pixel off its photographs.
    (define (camera-sized (camera Colmap-Camera) (width I64) (height I64)) (→ Colmap-Camera)
      (let ((across (/ (i64->f64 width) (i64->f64 (● camera width))))
            (down (/ (i64->f64 height) (i64->f64 (● camera height)))))
        (new Colmap-Camera
          (id (● camera id))
          (width width)
          (height height)
          (fx (* across (● camera fx)))
          (fy (* down (● camera fy)))
          (cx (* across (● camera cx)))
          (cy (* down (● camera cy))))))

    ;; The 16 floats of splat training's camera param: R's rows, t, then
    ;; fx, fy, cx and cy.
    (define (camera-values (camera Colmap-Camera) (image Colmap-Image)) (→ (List F64))
      (append (image-rotation image)
              (append (● image translation)
                      (list (● camera fx) (● camera fy) (● camera cx) (● camera cy)))))

    ;; ---- Points ----

    ;; id, position, color, error, then a track of 8 bytes an image that
    ;; sees the point, which training does not use.
    (define (read-points (bytes Bytes)) (→ (Result (List Colmap-Point) String))
      (records bytes "points3D.bin" (lambda (at) (point-at bytes at))))

    (define (point-at (bytes Bytes) (at I64)) (→ (Result (Pair Colmap-Point I64) String))
      (if (not (fits? bytes at 51))
          (Err "points3D.bin: truncated")
          (let ((next (+ (+ at 51) (* 8 (integer-at bytes (+ at 43) 8)))))
            (if (> next (array-length bytes))
                (Err "points3D.bin: truncated")
                (Ok (Pair (new Colmap-Point
                            (position (f64s-at bytes (+ at 8) 3))
                            (color (map (lambda (k)
                                          (/ (i64->f64 (byte-at bytes (+ at (+ 32 k)))) 255.0))
                                        (iota 3)))) next))))))

    ))
