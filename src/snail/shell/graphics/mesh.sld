;; The unit shapes low-poly scenes are built from, and each as a glTF
;; primitive the forward renderer draws: a shape's own vertices, so its
;; faces shade flat, then its triangles' indices.
;;
;;   (create-mesh! r (shape-gltf (Box) materials 0) (lambda (_) (Nil)) (None) (None))
(define-library (snail shell graphics mesh)
  (export
   Mesh
   Box
   Pyramid
   Prism
   Sphere
   Tile
   Tetrahedron
   Octahedron
   Geometry
   geometry
   all-meshes
   mesh-index
   Mesh-Vertex
   Shape-Data
   shape-data
   shape-gltf)
  (import
   (snail core base)
   (snail shell math)
   (snail shell wire)
   (snail shell graphics pod)
   (snail shell graphics gltf))
  (begin

    ;; ---- Shapes ----

    ;; Each stands on y = 0 within the unit cell around the origin: a box,
    ;; a square pyramid, a hexagonal prism, a sphere, a flat tile, a
    ;; tetrahedron and an octahedron.
    (enum Mesh
      (Box)
      (Pyramid)
      (Prism)
      (Sphere)
      (Tile)
      (Tetrahedron)
      (Octahedron)
      (deriving Serialize Deserialize))

    (define all-meshes (→ (List Mesh))
      (list (Box) (Pyramid) (Prism) (Sphere) (Tile) (Tetrahedron) (Octahedron)))

    (define (mesh-index (mesh Mesh)) (→ I64)
      (match mesh
        ((Box) 0)
        ((Pyramid) 1)
        ((Prism) 2)
        ((Sphere) 3)
        ((Tile) 4)
        ((Tetrahedron) 5)
        ((Octahedron) 6)))

    ;; ---- Geometry ----

    ;; Faces have their own vertices, so shading stays flat; texture
    ;; coordinates project the unit cell onto a face's main plane, top up on
    ;; upright faces.
    (record Mesh-Vertex
      ((position Vec3f)
       (normal Vec3f)
       (uv Vec2f))
      (deriving Pod))

    ;; A shape's vertices and the triangles over them.
    (record Geometry
      ((vertices (List Mesh-Vertex))
       (indices (List I32))))

    (define (point (x F64) (y F64) (z F64)) (→ Vec3f)
      (new Vec3f (x (f64->f32 x)) (y (f64->f32 y)) (z (f64->f32 z))))

    (define (minus (a Vec3f) (b Vec3f)) (→ Vec3f)
      (new Vec3f (x (- (● a x) (● b x))) (y (- (● a y) (● b y))) (z (- (● a z) (● b z)))))

    (define (cross (a Vec3f) (b Vec3f)) (→ Vec3f)
      (new Vec3f
        (x (- (* (● a y) (● b z)) (* (● a z) (● b y))))
        (y (- (* (● a z) (● b x)) (* (● a x) (● b z))))
        (z (- (* (● a x) (● b y)) (* (● a y) (● b x))))))

    ;; A convex face as a fan of triangles, its normal from its first three
    ;; corners.
    (define (face (corners (List Vec3f))) (→ Geometry)
      (let* ((a (list-ref corners 0))
             (normal (cross (minus (list-ref corners 1) a) (minus (list-ref corners 2) a))))
        (new Geometry
          (vertices (map (lambda (corner)
                           (new Mesh-Vertex
                             (position corner)
                             (normal normal)
                             (uv (projected normal corner))))
                         corners))
          (indices (concatenate (map (lambda (i) (list 0 (i64->i32 i) (i64->i32 (+ i 1))))
                                     (list-drop (iota (- (length corners) 1)) 1)))))))

    (define (projected (normal Vec3f) (corner Vec3f)) (→ Vec2f)
      (let ((nx (abs (● normal x))) (ny (abs (● normal y))) (nz (abs (● normal z))))
        (cond
         ((and (>= ny nx) (>= ny nz)) (new Vec2f (x (+ (● corner x) 0.5)) (y (+ (● corner z) 0.5))))
         ((>= nx nz) (new Vec2f (x (+ (● corner z) 0.5)) (y (- 1.0 (● corner y)))))
         (else (new Vec2f (x (+ (● corner x) 0.5)) (y (- 1.0 (● corner y))))))))

    ;; Faces joined into one shape, each face's indices moved past those
    ;; before it.
    (define (joined (faces (List Geometry))) (→ Geometry)
      (fold-left (lambda (shape next)
                   (let ((base (i64->i32 (length (● shape vertices)))))
                     (new Geometry
                       (vertices (append (● shape vertices) (● next vertices)))
                       (indices (append (● shape indices)
                                        (map (lambda (i) (+ i base)) (● next indices)))))))
                 (new Geometry (vertices (Nil)) (indices (Nil)))
                 faces))

    ;; A prism or pyramid of `sides` around y. A square's corners lie on a
    ;; larger circle, so a box spans the unit cell.
    (define (prism (sides I64) (top? Bool)) (→ Geometry)
      (let* ((radius (if (= sides 4) 0.70710678 0.5))
             (ring (lambda (y)
                     (map (lambda (i)
                            (let ((angle (/ (* (* 2.0 pi) (+ (i64->f64 i) 0.5)) (i64->f64 sides))))
                              (point (* radius (cos angle)) y (* radius (sin angle)))))
                          (iota sides))))
             (bottom (ring 0.0))
             (upper (ring 1.0))
             (around (map (lambda (i)
                            (let ((j (modulo (+ i 1) sides)))
                              (face (if top?
                                        (list (list-ref bottom i)
                                              (list-ref upper i)
                                              (list-ref upper j)
                                              (list-ref bottom j))
                                        (list (list-ref bottom i)
                                              (point 0.0 1.0 0.0)
                                              (list-ref bottom j))))))
                          (iota sides))))
        (joined (append around
                        (Cons (face bottom) (if top? (list (face (reverse upper))) (Nil)))))))

    (define (sphere) (→ Geometry)
      (let ((at (lambda (row column)
                  (let ((phi (/ (* pi (i64->f64 row)) 6.0))
                        (theta (/ (* (* 2.0 pi) (i64->f64 column)) 10.0)))
                    (point (* (* 0.5 (sin phi)) (cos theta))
                           (+ 0.5 (* 0.5 (cos phi)))
                           (* (* 0.5 (sin phi)) (sin theta)))))))
        (joined (concatenate
                 (map (lambda (row)
                        (map (lambda (column)
                               (face (distinct (list (at row column)
                                                     (at row (+ column 1))
                                                     (at (+ row 1) (+ column 1))
                                                     (at (+ row 1) column)))))
                             (iota 10)))
                      (iota 6))))))

    ;; A pole's quad has two corners at the pole: its face is a triangle.
    (define (distinct (corners (List Vec3f))) (→ (List Vec3f))
      (fold-left (lambda (kept corner)
                   (if (any? (lambda (other) (near? other corner)) kept)
                       kept
                       (append kept (list corner))))
                 (Nil)
                 corners))

    (define (near? (a Vec3f) (b Vec3f)) (→ Bool)
      (let ((d (minus a b)))
        (< (+ (+ (abs (● d x)) (abs (● d y))) (abs (● d z))) 0.000001)))

    ;; Triangular faces over corners, wound so their normals face outward.
    (define (solid (corners (List Vec3f)) (faces (List (List I64)))) (→ Geometry)
      (joined
       (map (lambda (corner-indices) (face (map (lambda (i) (list-ref corners i)) corner-indices)))
            faces)))

    (define (geometry (mesh Mesh)) (→ Geometry)
      (match mesh
        ((Box) (prism 4 #t))
        ((Pyramid) (prism 4 #f))
        ((Prism) (prism 6 #t))
        ((Sphere) (sphere))
        ((Tile)
         (face (list (point -0.5 0.0 -0.5)
                     (point -0.5 0.0 0.5)
                     (point 0.5 0.0 0.5)
                     (point 0.5 0.0 -0.5))))
        ((Tetrahedron)
         (solid (list (point 0.0 1.0 0.0)
                      (point 0.5 0.0 0.0)
                      (point -0.25 0.0 0.433)
                      (point -0.25 0.0 -0.433))
                (list (list 0 2 1) (list 0 3 2) (list 0 1 3) (list 1 2 3))))
        ((Octahedron)
         (solid (list (point 0.0 1.0 0.0)
                      (point 0.5 0.5 0.0)
                      (point 0.0 0.5 0.5)
                      (point -0.5 0.5 0.0)
                      (point 0.0 0.5 -0.5)
                      (point 0.0 0.0 0.0))
                (list (list 0 2 1)
                      (list 0 3 2)
                      (list 0 4 3)
                      (list 0 1 4)
                      (list 5 1 2)
                      (list 5 2 3)
                      (list 5 3 4)
                      (list 5 4 1))))))


    ;; ---- As glTF ----

    (define vertex-shape (→ (Shape Mesh-Vertex)) (shape))
    (define index-shape (→ (Shape I32)) (shape))

    (define (attribute (at I64) (step I64) (width I64) (component I64) (count I64)) (→ Attribute)
      (new Attribute
        (offset at)
        (stride step)
        (width width)
        (component component)
        (normalized #f)
        (count count)))

    ;; A shape's vertices then its indices, placed from `start` in a glTF's
    ;; buffer, and the primitive that draws them with material `material`.
    (record Shape-Data
      ((bytes Bytes)
       (primitive Primitive)))

    (define (shape-data (mesh Mesh) (start I64) (material I64)) (→ Shape-Data)
      (let* ((g (geometry mesh))
             (v (pack vertex-shape (● g vertices)))
             (n (length (● g vertices)))
             (normals (● (list-ref (● vertex-shape layout fields) 1) offset)))
        (new Shape-Data
          (bytes (array-append v (pack index-shape (● g indices))))
          (primitive (new Primitive
                       (positions (attribute start (stride vertex-shape) 3 5126 n))
                       (normals (Some (attribute (+ start normals) (stride vertex-shape) 3 5126 n)))
                       (uvs (None))
                       (tangents (None))
                       (joints (None))
                       (weights (None))
                       (indices (Some (attribute (+ start (array-length v))
                                                 4
                                                 1
                                                 5125
                                                 (length (● g indices)))))
                       (material material)
                       (low (list -0.5 0.0 -0.5))
                       (high (list 0.5 1.0 0.5)))))))

    ;; A glTF of the shape alone, drawn with `materials`' `material`.
    (define (shape-gltf (mesh Mesh) (materials (List Material)) (material I64)) (→ Gltf)
      (let ((d (shape-data mesh 0 material)))
        (new Gltf
          (buffers (list (new Buffer (source (Data-Source (● d bytes))) (start 0)
                              (length (array-length (● d bytes))))))
          (size (array-length (● d bytes)))
          (images (Nil))
          (materials materials)
          (placed (list (new Placed
                          (node -1)
                          (matrix
                           (list 1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0 1.0))
                          (primitive (● d primitive))))))))))
