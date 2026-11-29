;; What every rasterizing pass shares: cameras, `Camera-3D`, whose uniform
;; the shaders read as the struct `Camera3D`, and `Plane`, a texture with the
;; view passes draw to and read.
(define-library (snail shell graphics raster)
  (export
   Lens
   Pinhole
   Pinhole-Range
   Parallel
   Camera-3D
   Camera-3D-view-projection-set Camera-3D-inverse-set
   Camera-3D-scene-time-set
   camera-3d
   Plane
   make-plane
   release-plane)
  (import
   (snail core base)
   (snail shell math)
   (snail shell wire)
   (snail shell gpu)
   (snail shell graphics pod))
  (begin

    ;; ---- Cameras ----

    ;; A perspective lens's vertical field of view in radians, or how many
    ;; world units a parallel one shows up the screen.
    (enum Lens
      (Pinhole ((fov F64)))
      (Pinhole-Range ((fov F64) (near F64) (far F64)))
      (Parallel ((height F64))))

    ;; The view-projection and its inverse, the eye with 1 in w for a
    ;; parallel lens, the direction it looks, and the scene's time.
    (record Camera-3D
      ((view-projection Mat4x4f)
       (inverse Mat4x4f)
       (eye Vec4f)
       (forward Vec4f)
       (scene-time F32))
      (deriving Pod Serialize Deserialize))

    ;; Matrices here are 16 numbers, column by column.

    (define (camera-3d (eye Vec3f) (target Vec3f) (lens Lens) (aspect F64))
      (→ Camera-3D)
      (let* ((e (vec eye))
             (forward (normalized (minus (vec target) e)))
             (projection (projected lens aspect (length-of (minus (vec target) e))))
             (view (look e forward))
             (vp (multiply (● projection first) (● view first)))
             (direction (new Vec4f (x (f64->f32 (list-ref forward 0)))
                             (y (f64->f32 (list-ref forward 1)))
                             (z (f64->f32 (list-ref forward 2)))
                             (w 0.0))))
        (new Camera-3D
          (view-projection (matrix vp))
          (inverse (matrix (multiply (● view second) (● projection second))))
          (scene-time 0.0)
          (eye (new Vec4f
                 (x (● eye x))
                 (y (● eye y))
                 (z (● eye z))
                 (w (match lens ((Parallel _) 1.0) (_ 0.0)))))
          (forward direction))))

    ;; The view matrix and its inverse. Looking straight down, the top of
    ;; the screen is -z.
    (define (look (eye (List F64)) (forward (List F64))) (→ (Pair (List F64) (List F64)))
      (let* ((sky (if (> (abs (list-ref forward 1)) 0.999) (list 0.0 0.0 -1.0) (list 0.0 1.0 0.0)))
             (r (normalized (cross forward sky)))
             (u (cross r forward))
             (f forward))
        (new Pair
          (first (list (list-ref r 0) (list-ref u 0) (negate (list-ref f 0)) 0.0
                       (list-ref r 1) (list-ref u 1) (negate (list-ref f 1)) 0.0
                       (list-ref r 2) (list-ref u 2) (negate (list-ref f 2)) 0.0
                       (negate (dot r eye)) (negate (dot u eye)) (dot f eye) 1.0))
          (second (list (list-ref r 0) (list-ref r 1) (list-ref r 2) 0.0
                        (list-ref u 0) (list-ref u 1) (list-ref u 2) 0.0
                        (negate (list-ref f 0)) (negate (list-ref f 1)) (negate (list-ref f 2)) 0.0
                        (list-ref eye 0) (list-ref eye 1) (list-ref eye 2) 1.0)))))

    (define (perspective (fov F64) (aspect F64) (near F64) (far F64))
      (→ (Pair (List F64) (List F64)))
      (unless (and (> near 0.0) (> far near)) (panic "perspective needs 0 < near < far"))
      (let* ((f (/ 1.0 (tan (/ fov 2.0)))) (a (/ far (- near far))) (b (* near a)))
        (new Pair
          (first (list (/ f aspect) 0.0 0.0 0.0 0.0 f 0.0 0.0 0.0 0.0 a -1.0 0.0 0.0 b 0.0))
          (second (list (/ aspect f) 0.0 0.0 0.0 0.0 (/ 1.0 f) 0.0 0.0 0.0 0.0 0.0 (/ 1.0 b)
                        0.0 0.0 -1.0 (/ a b))))))

    ;; The projection and its inverse; depth runs from 0 at the near plane
    ;; to 1 at the far one, as WebGPU expects. A parallel lens sees from a
    ;; plane as far behind the eye as the target is ahead of it to four
    ;; times as far, so zooming never clips the ground.
    (define (projected (lens Lens) (aspect F64) (distance F64)) (→ (Pair (List F64) (List F64)))
      (match lens
        ((Pinhole fov) (perspective fov aspect 0.1 500.0))
        ((Pinhole-Range fov near far) (perspective fov aspect near far))
        ((Parallel height)
         (let* ((y (/ 2.0 height))
                (x (/ y aspect))
                (near (negate distance))
                (z (/ 1.0 (- near (* distance 4.0)))))
           (new Pair
             (first (list x 0.0 0.0 0.0 0.0 y 0.0 0.0 0.0 0.0 z 0.0 0.0 0.0 (* near z) 1.0))
             (second (list (/ 1.0 x)
                           0.0
                           0.0
                           0.0
                           0.0
                           (/ 1.0 y)
                           0.0
                           0.0
                           0.0
                           0.0
                           (/ 1.0 z)
                           0.0
                           0.0
                           0.0
                           (negate near)
                           1.0)))))))

    (define (multiply (a (List F64)) (b (List F64))) (→ (List F64))
      (map (lambda (index)
             (let ((column (quotient index 4)) (row (remainder index 4)))
               (fold-left (lambda (sum k)
                            (+ sum
                               (* (list-ref a (+ (* k 4) row)) (list-ref b (+ (* column 4) k)))))
                          0.0
                          (iota 4))))
           (iota 16)))

    (define (matrix (m (List F64))) (→ Mat4x4f)
      (let ((column (lambda (c)
                      (new Vec4f
                        (x (f64->f32 (list-ref m (* c 4))))
                        (y (f64->f32 (list-ref m (+ (* c 4) 1))))
                        (z (f64->f32 (list-ref m (+ (* c 4) 2))))
                        (w (f64->f32 (list-ref m (+ (* c 4) 3))))))))
        (new Mat4x4f (x (column 0)) (y (column 1)) (z (column 2)) (w (column 3)))))

    (define (vec (v Vec3f)) (→ (List F64))
      (list (f32->f64 (● v x)) (f32->f64 (● v y)) (f32->f64 (● v z))))

    (define (minus (a (List F64)) (b (List F64))) (→ (List F64))
      (map (lambda (i) (- (list-ref a i) (list-ref b i))) (iota 3)))

    (define (dot (a (List F64)) (b (List F64))) (→ F64)
      (fold-left (lambda (sum i) (+ sum (* (list-ref a i) (list-ref b i)))) 0.0 (iota 3)))

    (define (length-of (v (List F64))) (→ F64) (sqrt (dot v v)))

    (define (normalized (v (List F64))) (→ (List F64))
      (let ((l (length-of v))) (map (lambda (x) (/ x l)) v)))

    (define (cross (a (List F64)) (b (List F64))) (→ (List F64))
      (list (- (* (list-ref a 1) (list-ref b 2)) (* (list-ref a 2) (list-ref b 1)))
            (- (* (list-ref a 2) (list-ref b 0)) (* (list-ref a 0) (list-ref b 2)))
            (- (* (list-ref a 0) (list-ref b 1)) (* (list-ref a 1) (list-ref b 0)))))

    ;; ---- Planes ----

    ;; A target and the view the passes draw to and read. The two are made
    ;; together and let go together, so no view outlives its texture.
    (record Plane
      ((texture Gpu-Texture)
       (view Gpu-Texture-View)))

    (define (make-plane (gpu Gpu) (label String)
                        (width I32)
                        (height I32)
                        (format Texture-Format)
                        (usage (List Texture-Usage)))
      (→ Plane)
      (let ((texture ((● gpu create-texture) (new Texture-Descriptor
                                               (label label)
                                               (width (max 1 width))
                                               (height (max 1 height))
                                               (layers 1)
                                               (mips 1)
                                               (format format)
                                               (usage usage)))))
        (new Plane (texture texture) (view (view-of gpu texture 1)))))

    (define (release-plane (gpu Gpu) (plane Plane)) (→ Unit)
      ((● gpu destroy) (View-Object (● plane view)))
      ((● gpu destroy) (Texture-Object (● plane texture))))))
