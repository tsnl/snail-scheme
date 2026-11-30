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
   rgba8-image)
  (import
   (snail core base)
   (rename (snail shell tensor)
           (exp tensor-exp))
   (only (snail shell math) exp)
   (only (snail shell graphics scan) tiles)
   (snail shell graphics shaders))
  (begin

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
        (new Pair
          (first (concat (list (/ c safe) (negate (/ b safe)) (/ a safe)) 1))
          (second det))))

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
      (string-append "const WIDTH = " (show (● sensor width)) "u;\n"
                     "const HEIGHT = " (show (● sensor height)) "u;\n"
                     "const TILES_X = " (show (tiles-x sensor)) "u;\n"
                     "const TILES_Y = " (show (tiles-y sensor)) "u;\n"
                     "const TILE_COUNT = TILES_X * TILES_Y;\n"
                     "const TILE = " (show tile-side) "u;\n"
                     "const TILE_PIXELS = TILE * TILE;\n"
                     "const COUNT = " (show count) "u;\n"
                     "const CAPACITY = " (show (● sensor capacity)) "u;\n"))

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
      (string-append "const HEIGHT = " (show (list-ref shape 0)) "u;\n"
                     "const WIDTH = " (show (list-ref shape 1)) "u;\n"
                     "const CHANNELS = " (show (list-ref shape 2)) "u;\n"
                     "const TILES_X = " (show (tiles (list-ref shape 1) 16)) "u;\n"
                     "const TILES_Y = " (show (tiles (list-ref shape 0) 16)) "u;\n"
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

    ))
