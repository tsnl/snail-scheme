;; Extend an imported model with unit shapes, such as a car's lamp lenses.
;; Each shape's vertex and index data is added once. Each piece adds a
;; placement and a matte material, retaining the imported texture indices.
(define-library (snail shell game scenery)
  (export Piece piece rgb with-shapes)
  (import
   (snail core base)
   (snail shell math)
   (snail shell graphics gltf)
   (only (snail shell graphics mesh) Mesh shape-data all-meshes mesh-index)
   (snail shell graphics pod)
   (only (snail shell graphics forward scene) ObjectPose))
  (begin
    ;; A shape placed, scaled and turned by its yaw, its 0xRRGGBB color,
    ;; and how much it glows.
    (record Piece
      ((mesh Mesh)
       (position Vec3f)
       (scale Vec3f)
       (yaw F32)
       (color I32)
       (glow F32)))
    (define (piece (mesh Mesh) (position Vec3f) (scale Vec3f) (color I32) (glow F32)) (→ Piece)
      (new Piece (mesh mesh) (position position) (scale scale) (yaw 0.0) (color color) (glow glow)))
    ;; A 0xRRGGBB color.
    (define (rgb (red I32) (green I32) (blue I32)) (→ I32)
      (+ (* red 65536) (+ (* green 256) blue)))

    (record Shapes
      ((end I64)
       (buffers (List Buffer))
       (primitives (List Primitive))))

    (define (mesh-data (kit Shapes) (mesh Mesh)) (→ Shapes)
      (let* ((start (● kit end)) (d (shape-data mesh start 0)) (bytes (● d bytes)))
        (new Shapes (end (+ start (array-length bytes)))
             (buffers (Cons (new Buffer
                              (source (DataSource bytes))
                              (start start)
                              (length (array-length bytes)))
                            (● kit buffers)))
             (primitives (Cons (● d primitive) (● kit primitives))))))

    (define (linear (byte I32)) (→ F64)
      (let ((s (/ (i32->f64 byte) 255.0)))
        (if (<= s 0.04045) (/ s 12.92) (expt (/ (+ s 0.055) 1.055) 2.4))))

    (define (paint (part Piece)) (→ Material)
      (let* ((c (● part color))
             (color (map (lambda (k) (linear (remainder (quotient c k) 256))) (list 65536 256 1))))
        (new Material
          (occlusion-texture -1)
          (occlusion-strength 1.0)
          (base-color (append color (list 1.0)))
          (metallic 0.0)
          (roughness 0.78)
          (base-texture -1) (metal-rough-texture -1) (normal-texture -1) (normal-scale 1.0)
          (emissive (map (lambda (v) (* v (f32->f64 (● part glow)))) color))
          (emissive-texture -1)
          (alpha (OpaqueMaterial))
          (alpha-cutoff 0.5)
          (double-sided #t)
          (water #f) (ground-layer #f)
          (subsurface 0.0) (diffuse-transmission 0.0) (fiber-anisotropy 0.0))))

    (define (piece-pose (part Piece)) (→ ObjectPose)
      (let ((p (● part position)) (s (● part scale)) (angle (f32->f64 (● part yaw))))
        (new ObjectPose
          (place (new Vec4f (x (● p x)) (y (● p y)) (z (● p z)) (w (f64->f32 (cos angle)))))
          (size (new Vec4f (x (● s x)) (y (● s y)) (z (● s z)) (w (f64->f32 (sin angle))))))))

    (define (matrix (part Piece)) (→ (List F64))
      (let* ((pose (piece-pose part)) (s (● pose size)) (p (● pose place))
             (c (● p w)) (a (● s w)))
        (map f32->f64 (list (* c (● s x)) 0.0 (negate (* a (● s x))) 0.0
                            0.0 (● s y) 0.0 0.0
                            (* a (● s z)) 0.0 (* c (● s z)) 0.0
                            (● p x) (● p y) (● p z) 1.0))))

    (define (with-shapes (source Gltf) (parts (List Piece))) (→ Gltf)
      (let* ((kit (fold-left mesh-data
                             (new Shapes (end (● source size)) (buffers (Nil)) (primitives (Nil)))
                             all-meshes))
             (shapes (list->array (reverse (● kit primitives))))
             (materials (scene-materials source))
             (first (length materials))
             (placed (map-indexed (lambda (i p)
                                    (new Placed (node -1) (matrix (matrix p))
                                         (primitive (Primitive-material-set
                                                     (array-ref shapes (mesh-index (● p mesh)))
                                                     (+ first i)))))
                                  parts)))
        (new Gltf (buffers (append (● source buffers) (reverse (● kit buffers)))) (size (● kit end))
             (images (● source images)) (materials (append materials (map paint parts)))
             (placed (append (● source placed) placed)))))))
