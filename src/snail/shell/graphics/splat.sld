;; Gaussian splats drawn as sorted, blended quads, and 3D Gaussian
;; Splatting's PLY files, read into a cloud and written from one.
(define-library (snail shell graphics splat)
  (export
   Gaussian
   Splat-Camera
   Projected
   gaussian-shape
   gaussian-word
   harmonic-words
   harmonic-half
   write-harmonics!
   Cloud
   pack-cloud
   cloud-center
   cloud-gaussian
   cloud-coefficient
   splat-camera
   Splats
   make-splats
   write-cloud
   write-transforms
   sort-splats
   draw-splats
   release-splats
   read-ply
   Trained
   write-ply)
  (import
   (snail core base)
   (only (snail shell math) tan half-bits half-value exp)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics kernel)
   (snail shell graphics shaders))
  (begin

    ;; ---- Interfaces ----

    ;; A gaussian where its transform puts the origin: its center, its row
    ;; of the transforms table, its orientation as a unit quaternion x, y,
    ;; z, w, and its standard deviations along its axes as x, y and z with
    ;; its opacity, from 0 to 1, as w. The quaternion and the deviations
    ;; with the opacity are f16s (`Vec4h`), so a record is 32 bytes where
    ;; floats took 48. The center stays a float: f16s step by 0.004 six
    ;; units from the origin, more than a tenth of the size of three in
    ;; four of bicycle's trained gaussians. Values are activated already: a
    ;; 3DGS file's log scales and opacity logits are taken through exp and
    ;; the sigmoid when read.
    (record Gaussian
      ((position Vec3f)
       (transform I32)
       (rotation Vec4h)
       (scale-opacity Vec4h))
      (deriving Pod))

    ;; The camera: the view matrix, looking down -z; the eye; the focal
    ;; lengths in pixels across and up; and the target's size in pixels.
    (record Splat-Camera
      ((view Mat4x4f)
       (eye Vec4f)
       (focal Vec2f)
       (viewport Vec2f))
      (deriving Pod))

    ;; A gaussian on the screen, as the projection writes it for the draw:
    ;; its conic (the inverse 2D covariance's xx, xy and yy), its color and
    ;; opacity, its center in pixels from the target's center, and the
    ;; radius in pixels its square covers, 0 when it is culled.
    (record Projected
      ((conic Vec4f)
       (color Vec4f)
       (center Vec2f)
       (radius F32))
      (deriving Pod))

    (define gaussian-shape (→ (Shape Gaussian)) (shape))

    (define camera-shape (→ (Shape Splat-Camera)) (shape))

    (define projected-shape (→ (Shape Projected)) (shape))

    ;; Where a field of `Gaussian` starts in its record, in 32-bit words.
    (define (gaussian-word (name String)) (→ I64)
      (match (find (lambda (f) (= (● f name) name)) (● gaussian-shape layout fields))
        ((Some f) (quotient (● f offset) 4))
        ((None) (panic (string-append "splat: a Gaussian has no field " name)))))

    (define transform-shape (→ (Shape Mat4x4f)) (shape))

    ;; ---- Coefficients ----

    ;; Each gaussian's coefficients, 16 colors of red, green and blue, are
    ;; binary16 halves two to a 32-bit word, low half first, as WGSL's
    ;; `unpack2x16float` reads them: 26 words, 104 bytes, where 48 floats
    ;; took 192. Each degree starts a word of its own, so that a reader of
    ;; one degree unpacks only its words; the half after each degree's last
    ;; color is padding. So color k's halves start at 3k plus its degree.
    (define harmonic-words (→ I64) 26)

    (define (harmonic-half (k I64)) (→ I64) (+ (* 3 k) (color-degree k)))

    (define (color-degree (k I64)) (→ I64)
      (cond ((= k 0) 0)
            ((< k 4) 1)
            ((< k 9) 2)
            (else 3)))

    ;; Gaussian i's words from up to 48 floats of coefficients from color
    ;; 0, each rounded to the nearest half; those missing are 0.
    (define (write-harmonics! (bytes Bytes) (i I64) (floats (List F32))) (→ Unit)
      (let ((values (list->array floats)))
        (for-each (lambda (w)
                    (write-word! bytes
                                 (* 4 (+ (* i harmonic-words) w))
                                 (i64-or (half-at values (* 2 w))
                                         (i64-shift-left (half-at values (+ (* 2 w) 1)) 16))))
                  (iota harmonic-words))))

    ;; The bits of the half at place h of a gaussian's words: the float of
    ;; its degree's colors there, or 0 for the padding and for floats not
    ;; given.
    (define (half-at (values (Array F32)) (h I64)) (→ I64)
      (let* ((d (cond ((< h 4) 0)
                      ((< h 14) 1)
                      ((< h 30) 2)
                      (else 3)))
             (offset (- h (harmonic-half (* d d))))
             (f (+ (* 3 (* d d)) offset)))
        (if (or (>= offset (* 3 (+ (* 2 d) 1))) (>= f (array-length values)))
            0
            (half-bits (array-ref values f)))))

    (define (write-word! (bytes Bytes) (at I64) (word I64)) (→ Unit)
      (for-each (lambda (k)
                  (array-set! bytes
                              (+ at k)
                              (i32->u8 (i64->i32 (i64-and (i64-shift-right/logical word (* 8 k))
                                                          255)))))
                (iota 4)))

    ;; Channel c of color k of gaussian i's coefficients, as its half holds
    ;; it.
    (define (cloud-coefficient (cloud Cloud) (i I64) (k I64) (c I64)) (→ F64)
      (let* ((h (+ (harmonic-half k) c))
             (at (* 4 (+ (* i harmonic-words) (quotient h 2))))
             (byte (lambda (j)
                     (i64-shift-left (i32->i64 (u8->i32 (array-ref (● cloud harmonics) (+ at j))))
                                     (* 8 j))))
             (word (i64-or (i64-or (byte 0) (byte 1)) (i64-or (byte 2) (byte 3)))))
        (half-value (i64-and (i64-shift-right/logical word (* 16 (remainder h 2))) 65535))))

    (define project-code
      (→ String)
      (string-append (declarations gaussian-shape)
                     (declarations camera-shape)
                     (declarations projected-shape)
                     splat-project-shader))

    (define draw-code
      (→ String)
      (string-append (declarations camera-shape) (declarations projected-shape) splat-draw-shader))

    ;; ---- Clouds ----

    ;; Gaussians packed for the GPU: `count` of them, their records at the
    ;; stride of `gaussian-shape`, and their coefficients, `harmonic-words`
    ;; each.
    (record Cloud
      ((count I64)
       (gaussians Bytes)
       (harmonics Bytes)))

    ;; Gaussians with their coefficients, each a list of up to 16 colors
    ;; from degree 0; those missing are 0.

    (define (pack-cloud (gaussians (List Gaussian)) (harmonics (List (List Vec3f)))) (→ Cloud)
      (let ((bytes (make-array (* (length gaussians) (* 4 harmonic-words)) (i32->u8 0))))
        (for-each (lambda (pair)
                    (write-harmonics! bytes
                                      (● pair first)
                                      (concatenate (map color-floats (● pair second)))))
                  (zip (iota (length harmonics)) harmonics))
        (new Cloud
          (count (length gaussians))
          (gaussians (pack gaussian-shape gaussians))
          (harmonics bytes))))

    ;; Gaussian `i`'s center, read back from its packed record, whose
    ;; first field it is.
    (define (cloud-center (cloud Cloud) (i I64)) (→ (List F64))
      (let ((byte (lambda (at shift)
                    (i32-shift-left (u8->i32 (array-ref (● cloud gaussians) at)) shift))))
        (map (lambda (axis)
               (let ((at (+ (* i (stride gaussian-shape)) (* 4 axis))))
                 (f32->f64 (bits->f32 (i32-or (i32-or (byte at 0) (byte (+ at 1) 8))
                                              (i32-or (byte (+ at 2) 16) (byte (+ at 3) 24)))))))
             (iota 3))))

    ;; Gaussian i of a cloud, read back from its record: its f16s are the
    ;; values they hold, not those written.
    (define (cloud-gaussian (cloud Cloud) (i I64)) (→ Gaussian)
      (let* ((at (* i (stride gaussian-shape)))
             (word (lambda (k) (record-word (● cloud gaussians) (+ at (* 4 k)))))
             (float (lambda (k) (bits->f32 (i64->i32 (word k)))))
             (halves (lambda (k)
                       (let ((half (lambda (w) (f64->f32 (half-value w)))))
                         (new Vec4h
                           (x (half (i64-and (word k) 65535)))
                           (y (half (i64-shift-right/logical (word k) 16)))
                           (z (half (i64-and (word (+ k 1)) 65535)))
                           (w (half (i64-shift-right/logical (word (+ k 1)) 16))))))))
        (new Gaussian
          (position (new Vec3f (x (float 0)) (y (float 1)) (z (float 2))))
          (transform (i64->i32 (word (gaussian-word "transform"))))
          (rotation (halves (gaussian-word "rotation")))
          (scale-opacity (halves (gaussian-word "scale-opacity"))))))

    ;; The little-endian word at byte `at`, unsigned.
    (define (record-word (bytes Bytes) (at I64)) (→ I64)
      (fold-left (lambda (word k)
                   (i64-or word
                           (i64-shift-left (i32->i64 (u8->i32 (array-ref bytes (+ at k))))
                                           (* 8 k))))
                 0
                 (iota 4)))

    (define (color-floats (color Vec3f)) (→ (List F32))
      (list (● color x) (● color y) (● color z)))

    ;; ---- Cameras ----

    ;; A pinhole at `eye` looking at `target` with `up` up the screen, its
    ;; vertical field of view `fov` in radians, onto a target of `width`
    ;; by `height` pixels.

    (define (splat-camera (eye Vec3f) (target Vec3f) (up Vec3f) (fov F64) (width I32) (height I32))
      (→ Splat-Camera)
      (let ((focal (/ (* 0.5 (i32->f64 height)) (tan (/ fov 2.0)))))
        (new Splat-Camera
          (view (look-at (vec eye) (vec target) (vec up)))
          (eye (new Vec4f (x (● eye x)) (y (● eye y)) (z (● eye z)) (w 1.0)))
          (focal (new Vec2f (x (f64->f32 focal)) (y (f64->f32 focal))))
          (viewport (new Vec2f (x (i32->f32 width)) (y (i32->f32 height)))))))

    ;; The view matrix: right, up and backward as its rows, then the eye
    ;; moved to the origin.

    (define (look-at (eye (List F64)) (target (List F64)) (up (List F64))) (→ Mat4x4f)
      (let* ((f (normalized (minus target eye)))
             (r (normalized (cross f up)))
             (u (cross r f))
             (row (lambda (axis sign) (map (lambda (x) (* sign x)) axis))))
        (columns (list (row r 1.0) (row u 1.0) (row f -1.0))
                 (list (negate (dot r eye)) (negate (dot u eye)) (dot f eye)))))

    ;; A matrix from the rows of its linear part and its translation.

    (define (columns (rows (List (List F64))) (translation (List F64))) (→ Mat4x4f)
      (let ((column (lambda (c)
                      (new Vec4f
                        (x (f64->f32 (list-ref (list-ref rows 0) c)))
                        (y (f64->f32 (list-ref (list-ref rows 1) c)))
                        (z (f64->f32 (list-ref (list-ref rows 2) c)))
                        (w 0.0)))))
        (new Mat4x4f
          (x (column 0))
          (y (column 1))
          (z (column 2))
          (w (new Vec4f
               (x (f64->f32 (list-ref translation 0)))
               (y (f64->f32 (list-ref translation 1)))
               (z (f64->f32 (list-ref translation 2)))
               (w 1.0))))))

    (define (vec (v Vec3f)) (→ (List F64))
      (list (f32->f64 (● v x)) (f32->f64 (● v y)) (f32->f64 (● v z))))

    (define (minus (a (List F64)) (b (List F64))) (→ (List F64))
      (map (lambda (i) (- (list-ref a i) (list-ref b i))) (iota 3)))

    (define (dot (a (List F64)) (b (List F64))) (→ F64)
      (fold-left (lambda (sum i) (+ sum (* (list-ref a i) (list-ref b i)))) 0.0 (iota 3)))

    (define (normalized (v (List F64))) (→ (List F64))
      (let ((l (sqrt (dot v v)))) (map (lambda (x) (/ x l)) v)))

    (define (cross (a (List F64)) (b (List F64))) (→ (List F64))
      (list (- (* (list-ref a 1) (list-ref b 2)) (* (list-ref a 2) (list-ref b 1)))
            (- (* (list-ref a 2) (list-ref b 0)) (* (list-ref a 0) (list-ref b 2)))
            (- (* (list-ref a 0) (list-ref b 1)) (* (list-ref a 1) (list-ref b 0)))))

    ;; ---- Splats ----

    ;; What a program keeps: its capacities; the gaussians, their
    ;; coefficients and the transforms; the camera's uniform; what the
    ;; projection writes for the draw, and the keys and values it sorts;
    ;; the sorter; and the projection's and the draw's shaders, pipelines
    ;; and bind groups.
    (record Splats
      ((capacity I64)
       (transform-capacity I64)
       (gaussians Gpu-Buffer)
       (harmonics Gpu-Buffer)
       (transforms Gpu-Buffer)
       (camera Gpu-Buffer)
       (projected Gpu-Buffer)
       (keys Gpu-Buffer)
       (values Gpu-Buffer)
       (sorter Sorter)
       (project-module Gpu-Shader-Module)
       (project-pipeline Gpu-Compute-Pipeline)
       (project-group Gpu-Bind-Group)
       (draw-module Gpu-Shader-Module)
       (draw-pipeline Gpu-Render-Pipeline)
       (draw-group Gpu-Bind-Group)))

    ;; Room for `capacity` gaussians and `transform-capacity` transforms,
    ;; drawn onto a target of `format`. Every transform starts as the
    ;; identity. The projection reads the camera, gaussians, coefficients
    ;; and transforms, and writes the projected gaussians, keys and values;
    ;; the draw reads the camera, the projected gaussians, and the values
    ;; in sorted order.

    (define (make-splats (gpu G) (label String)
                         (format Texture-Format)
                         (capacity I64)
                         (transform-capacity I64))
      (→ Splats) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((buffer (lambda (name size) (splat-buffer gpu (string-append label "/" name) size)))
             (camera (camera-buffer gpu label))
             (gaussians (buffer "gaussians" (* capacity (stride gaussian-shape))))
             (harmonics (buffer "harmonics" (* capacity (* 4 harmonic-words))))
             (transforms (buffer "transforms" (* transform-capacity 64)))
             (projected (buffer "projected" (* capacity (stride projected-shape))))
             (keys (buffer "keys" (* capacity 4)))
             (values (buffer "values" (* capacity 4)))
             (project-module (module-of gpu "splat/project" project-code))
             (project-pipeline (project-pipeline-of gpu project-module))
             (draw-module (module-of gpu "splat/draw" draw-code))
             (draw-pipeline (draw-pipeline-of gpu draw-module format)))
        (write-buffer gpu transforms
                      0
                      (pack transform-shape
                            (map (lambda (_) identity) (iota transform-capacity))))
        (new Splats
          (capacity capacity)
          (transform-capacity transform-capacity)
          (gaussians gaussians)
          (harmonics harmonics)
          (transforms transforms)
          (camera camera)
          (projected projected)
          (keys keys)
          (values values)
          (sorter (let ((lane (new Sort-Lane (keys keys) (values values))))
                    (make-sorter gpu (string-append label "/order") lane lane capacity 32 (None))))
          (project-module project-module)
          (project-pipeline project-pipeline)
          (project-group
           (splat-group gpu label
                        (Compute-Pipeline project-pipeline)
                        (list camera gaussians harmonics transforms projected keys values)))
          (draw-module draw-module)
          (draw-pipeline draw-pipeline)
          (draw-group
           (splat-group gpu
                        label
                        (Render-Pipeline draw-pipeline)
                        (list camera projected values))))))

    (define (splat-buffer (gpu G) (label String) (size I64))
      (→ Gpu-Buffer)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (create-buffer gpu (new Buffer-Descriptor
                           (label label)
                           (size (i64->i32 size))
                           (usage (list (Storage) (Copy-Src) (Copy-Dst))))))

    (define (camera-buffer (gpu G) (label String)) (→ Gpu-Buffer) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-buffer gpu (new Buffer-Descriptor
                           (label (string-append label "/camera"))
                           (size (i64->i32 (stride camera-shape)))
                           (usage (list (Uniform) (Copy-Dst))))))

    (define identity
      (→ Mat4x4f)
      (columns (list (list 1.0 0.0 0.0) (list 0.0 1.0 0.0) (list 0.0 0.0 1.0)) (list 0.0 0.0 0.0)))

    ;; A group binding each buffer whole, at bindings 0, 1, and so on.

    (define (splat-group (gpu G)
                         (label String)
                         (pipeline Gpu-Pipeline)
                         (buffers (List Gpu-Buffer)))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-bind-group gpu (new Bind-Group-Descriptor
                               (label (string-append "splat/" label))
                               (pipeline pipeline)
                               (group 0)
                               (entries (map-indexed (lambda (binding buffer)
                                                       (Buffer-Entry (i64->i32 binding)
                                                                     buffer
                                                                     0
                                                                     0))
                                                     buffers)))))

    (define (module-of (gpu G) (label String) (code String))
      (→ Gpu-Shader-Module) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (create-shader-module gpu (new Shader-Module-Descriptor (label label) (code code))))

    (define (project-pipeline-of (gpu G) (module Gpu-Shader-Module))
      (→ Gpu-Compute-Pipeline) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (create-compute-pipeline gpu
                               (new Compute-Pipeline-Descriptor
                                 (label "splat/project")
                                 (module module)
                                 (entry "project"))))

    ;; Squares blended over what is drawn, untested by depth.

    (define (draw-pipeline-of (gpu G) (module Gpu-Shader-Module) (format Texture-Format))
      (→ Gpu-Render-Pipeline) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-render-pipeline gpu
                              (new Render-Pipeline-Descriptor
                                (label "splat/draw")
                                (module module)
                                (vertex-entry "splat_vertex")
                                (buffers (Nil))
                                (fragment (Some (new Fragment-State
                                                  (entry "splat_fragment")
                                                  (targets
                                                   (list (Some (new Color-Target
                                                                 (format format)
                                                                 (blend (Some over)))))))))
                                (topology (Triangle-Strip))
                                (cull (Cull-None))
                                (depth (None)))))

    ;; ---- Writing splats ----

    ;; A cloud's gaussians from gaussian `first` on, 65,536 at a time: a
    ;; write's bytes are copied whole into the runtime's memory on their
    ;; way to the device, and a trained scene's coefficients run to
    ;; hundreds of megabytes.

    (define (write-cloud (gpu G) (splats Splats) (first I64) (cloud Cloud))
      (→ Unit) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (unless (<= (+ first (● cloud count)) (● splats capacity))
        (panic "splat: the cloud does not fit in its splats"))
      (for-each (lambda (from)
                  (let ((to (min (● cloud count) (+ from 65536))))
                    (write-rows gpu (● splats gaussians)
                                (stride gaussian-shape)
                                (+ first from)
                                (● cloud gaussians)
                                from
                                to)
                    (write-rows gpu (● splats harmonics)
                                (* 4 harmonic-words)
                                (+ first from)
                                (● cloud harmonics)
                                from
                                to)))
                (map (lambda (k) (* k 65536)) (iota (quotient (+ (● cloud count) 65535) 65536)))))

    ;; Rows `from` to `to` of `bytes`, each `width` bytes, written at row
    ;; `at` of a buffer.
    (define (write-rows (gpu G) (buffer Gpu-Buffer)
                        (width I64)
                        (at I64)
                        (bytes Bytes)
                        (from I64)
                        (to I64))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (write-buffer gpu
                    buffer
                    (i64->i32 (* at width))
                    (subarray bytes (* from width) (* to width))))

    ;; The transforms table from its first row; rows not given keep theirs.

    (define (write-transforms (gpu G) (splats Splats) (transforms (List Mat4x4f)))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (unless (<= (length transforms) (● splats transform-capacity))
        (panic "splat: more transforms than the splats have room for"))
      (write-buffer gpu (● splats transforms) 0 (pack transform-shape transforms)))

    ;; ---- Drawing ----

    ;; Every gaussian projected under the camera and sorted far to near,
    ;; in the caller's compute pass.

    (define (sort-splats (gpu G) (pass Gpu-Compute-Pass) (splats Splats) (camera Splat-Camera))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (write-buffer gpu (● splats camera) 0 (pod-bytes camera-shape camera))
      (set-compute-pipeline gpu pass (● splats project-pipeline))
      (set-compute-bind-group gpu pass 0 (● splats project-group))
      (dispatch-workgroups gpu pass (i64->i32 (quotient (+ (● splats capacity) 255) 256)) 1 1)
      (dispatch-sort gpu pass (● splats sorter)))

    ;; Every gaussian, in the order the last `sort-splats` found, onto a
    ;; target whose size the camera gave.

    (define (draw-splats (gpu G) (pass Gpu-Render-Pass) (splats Splats))
      (→ Unit) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (set-pipeline gpu pass (● splats draw-pipeline))
      (set-bind-group gpu pass 0 (● splats draw-group))
      (draw gpu pass 4 (i64->i32 (● splats capacity)) 0 0))

    ;; Everything the splats made goes at the next submit.
    (define (release-splats (gpu G) (s Splats)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (release-sorter gpu (● s sorter))
      (for-each (lambda (object) (destroy gpu object))
                (append (map Buffer-Object
                             (list (● s gaussians)
                                   (● s harmonics)
                                   (● s transforms)
                                   (● s camera)
                                   (● s projected)
                                   (● s keys)
                                   (● s values)))
                        (list (Bind-Group-Object (● s project-group))
                              (Compute-Pipeline-Object (● s project-pipeline))
                              (Module-Object (● s project-module))
                              (Bind-Group-Object (● s draw-group))
                              (Pipeline-Object (● s draw-pipeline))
                              (Module-Object (● s draw-module))))))

    ;; ---- PLY files ----

    ;; The PLY files 3D Gaussian Splatting trains: read into a `Cloud` for
    ;; (snail shell graphics splat), and written from a cloud as training
    ;; keeps it. Such a file is a text header naming one
    ;; `vertex` element's float properties, then each vertex's floats,
    ;; little-endian:
    ;;
    ;;   ply
    ;;   format binary_little_endian 1.0
    ;;   element vertex 1000
    ;;   property float x            ; and y, z: the center
    ;;   property float f_dc_0       ; and 1, 2: the degree-0 color
    ;;   property float f_rest_0     ; ... the higher degrees, red's then
    ;;                               ;     green's then blue's, if any
    ;;   property float opacity      ; a logit
    ;;   property float scale_0      ; and 1, 2: log standard deviations
    ;;   property float rot_0        ; and 1, 2, 3: a quaternion w, x, y, z
    ;;   end_header
    ;;
    ;; Other float properties, such as normals, are skipped. `read-ply` parses
    ;; the header into where each property sits, then activates each gaussian
    ;; as `Gaussian` expects: scales through exp, the opacity through the
    ;; sigmoid, and the quaternion normalized. Every gaussian is given the same
    ;; row of the transforms table, so a file is one posable cloud.
    ;;
    ;; `write-ply` writes the file the reference implementation would, its
    ;; properties in the reference's order with a zero normal after the
    ;; center, so what reads the reference's files reads these.

    ;; ---- The header ----

    ;; Where a file's floats begin, how many vertices it has and how many
    ;; floats each, and where each property this reader uses sits among
    ;; them: the center, the degree-0 color, the higher degrees'
    ;; coefficients of each channel in turn, the opacity, the scales and
    ;; the quaternion.
    (record Properties
      ((start I64)
       (count I64)
       (stride I64)
       (position (List I64))
       (dc (List I64))
       (rest (List I64))
       (opacity I64)
       (scale (List I64))
       (rotation (List I64))))

    ;; The header's bytes run to the end of its `end_header` line.

    (define (header-end (bytes Bytes)) (→ (Option I64))
      (let ((marker (map char->i32 (string->list "end_header\n"))))
        (find-bytes bytes marker 0 (min (array-length bytes) 65536))))

    (define (find-bytes (bytes Bytes) (marker (List I32)) (at I64) (limit I64)) (→ (Option I64))
      (cond ((> (+ at (length marker)) limit) (None))
            ((bytes-at? bytes marker at) (Some (+ at (length marker))))
            (else (find-bytes bytes marker (+ at 1) limit))))

    (define (bytes-at? (bytes Bytes) (marker (List I32)) (at I64)) (→ Bool)
      (match marker
        ((Nil) #t)
        ((Cons byte rest)
         (and (= (u8->i32 (array-ref bytes at)) byte) (bytes-at? bytes rest (+ at 1))))))

    ;; Each line of the header, as its words.

    (define (header-lines (bytes Bytes) (end I64)) (→ (List (List String)))
      (map (lambda (line) (filter (lambda (word) (not (= word ""))) (split line #\space)))
           (split
            (list->string (map (lambda (index) (integer->char (u8->i64 (array-ref bytes index))))
                               (iota end)))
            #\newline)))

    (define (u8->i64 (byte U8)) (→ I64) (i32->i64 (u8->i32 byte)))

    (define (split (text String) (separator Char)) (→ (List String))
      (match (string-index text separator)
        ((Some at)
         (Cons (substring text 0 at)
               (split (substring text (+ at 1) (string-length text)) separator)))
        ((None) (list text))))

    ;; Whether a line begins with these words.

    (define (begins? (line (List String)) (words (List String))) (→ Bool)
      (match words
        ((Nil) #t)
        ((Cons word rest)
         (match line
           ((Cons first more) (and (= first word) (begins? more rest)))
           ((Nil) #f)))))

    ;; The vertex count and the names of its properties, in order, from a
    ;; binary little-endian header whose vertex properties are all floats.

    (define (vertex-element (lines (List (List String))))
      (→ (Result (Pair I64 (List String)) String))
      (cond ((not (and (not (null? lines)) (begins? (list-ref lines 0) (list "ply"))))
             (Err "ply: not a PLY file"))
            ((not (any? (lambda (line) (begins? line (list "format" "binary_little_endian")))
                        lines))
             (Err "ply: only binary little-endian PLY files are read"))
            (else
             (match (list-index (lambda (line) (begins? line (list "element" "vertex"))) lines)
               ((Some at)
                (match (string->i64 (list-ref (list-ref lines at) 2))
                  ((Some count) (property-names count (list-tail lines (+ at 1)) (Nil)))
                  ((None) (Err "ply: the vertex count is not a number"))))
               ((None) (Err "ply: the file has no vertex element"))))))

    ;; Property lines up to the next element or the header's end.

    (define (property-names (count I64) (lines (List (List String))) (names (List String)))
      (→ (Result (Pair I64 (List String)) String))
      (match lines
        ((Cons line rest)
         (cond ((and (begins? line (list "property" "float")) (= (length line) 3))
                (property-names count rest (Cons (list-ref line 2) names)))
               ((begins? line (list "property")) (Err "ply: every vertex property must be a float"))
               (else (Ok (Pair count (reverse names))))))
        ((Nil) (Ok (Pair count (reverse names))))))

    ;; Where each property this reader uses sits among the names.

    (define (properties (start I64) (count I64) (names (List String)))
      (→ (Result Properties String))
      (let* ((index (lambda (name) (list-index (lambda (other) (= other name)) names)))
             (all (lambda (prefix n)
                    (map (lambda (k) (index (string-append prefix (repr k)))) (iota n))))
             (rest (filter (lambda (name)
                             (and (> (string-length name) 7) (string-prefix? "f_rest_" name)))
                           names))
             (wanted (concatenate
                      (list (list (index "x") (index "y") (index "z") (index "opacity"))
                            (all "f_dc_" 3)
                            (all "scale_" 3)
                            (all "rot_" 4)
                            (all "f_rest_" (length rest))))))
        (match (present wanted)
          ((None) (Err "ply: a 3D Gaussian Splatting property is missing"))
          ((Some at)
           (if (any? (lambda (n) (= n (length rest))) (list 0 9 24 45))
               (Ok (placed start count (length names) at))
               (Err "ply: the f_rest properties are no whole degree of harmonics"))))))

    ;; Every index, if each was found.

    (define (present (indices (List (Option I64)))) (→ (Option (List I64)))
      (match indices
        ((Nil) (Some (Nil)))
        ((Cons (Some at) rest)
         (match (present rest)
           ((Some found) (Some (Cons at found)))
           ((None) (None))))
        ((Cons (None) _) (None))))

    ;; The indices in the order `properties` asked for them.

    (define (placed (start I64) (count I64) (stride I64) (at (List I64))) (→ Properties)
      (new Properties
        (start start)
        (count count)
        (stride stride)
        (position (take at 3))
        (dc (take (list-drop at 4) 3))
        (rest (list-drop at 14))
        (opacity (list-ref at 3))
        (scale (take (list-drop at 7) 3))
        (rotation (take (list-drop at 10) 4))))

    ;; ---- Reading a file ----

    ;; A file's gaussians, every one on row `transform`.

    (define (read-ply (bytes Bytes) (transform I32)) (→ (Result Cloud String))
      (match (header-end bytes)
        ((None) (Err "ply: the header has no end_header line"))
        ((Some start)
         (match (vertex-element (header-lines bytes start))
           ((Err message) (Err message))
           ((Ok element)
            (match (properties start (● element first) (● element second))
              ((Err message) (Err message))
              ((Ok p)
               (if (< (array-length bytes) (+ start (* 4 (* (● p count) (● p stride)))))
                   (Err "ply: the file ends before its last vertex")
                   (Ok (cloud-of bytes p transform))))))))))

    ;; Each gaussian and its coefficients written where the GPU reads them,
    ;; into arrays local to this call.

    (define (cloud-of (bytes Bytes) (p Properties) (transform I32)) (→ Cloud)
      (let* ((gaussians (make-array (* (● p count) (stride gaussian-shape)) (i32->u8 0)))
             (harmonics (make-array (* (● p count) (* 4 harmonic-words)) (i32->u8 0))))
        (for-each (lambda (i)
                    (let ((float (lambda (property) (float-at bytes p i property))))
                      (pod-write (gaussian-of float p transform)
                                 gaussians
                                 (* i (stride gaussian-shape)))
                      (write-harmonics! harmonics i (coefficients float p))))
                  (iota (● p count)))
        (new Cloud (count (● p count)) (gaussians gaussians) (harmonics harmonics))))

    ;; Vertex i's float at property index `property`, little-endian.

    (define (float-at (bytes Bytes) (p Properties) (i I64) (property I64)) (→ F32)
      (let* ((at (+ (● p start) (* 4 (+ (* i (● p stride)) property))))
             (byte (lambda (k shift) (i32-shift-left (u8->i32 (array-ref bytes (+ at k))) shift))))
        (bits->f32 (i32-or (i32-or (byte 0 0) (byte 1 8)) (i32-or (byte 2 16) (byte 3 24))))))

    (define (gaussian-of (float (Fn I64 → F32)) (p Properties) (transform I32)) (→ Gaussian)
      (let ((v (lambda (indices) (map (lambda (index) (f32->f64 (float index))) indices))))
        (new Gaussian
          (position (vec3 (v (● p position))))
          (transform transform)
          (rotation (quaternion (v (● p rotation))))
          (scale-opacity
           (let ((s (map exp (v (● p scale)))))
             (new Vec4h
               (x (f64->f32 (list-ref s 0)))
               (y (f64->f32 (list-ref s 1)))
               (z (f64->f32 (list-ref s 2)))
               (w (f64->f32 (/ 1.0 (+ 1.0 (exp (negate (f32->f64 (float (● p opacity)))))))))))))))

    (define (vec3 (v (List F64))) (→ Vec3f)
      (new Vec3f
        (x (f64->f32 (list-ref v 0)))
        (y (f64->f32 (list-ref v 1)))
        (z (f64->f32 (list-ref v 2)))))

    ;; A file's w, x, y, z, normalized, as x, y, z, w.

    (define (quaternion (q (List F64))) (→ Vec4h)
      (let ((l (sqrt (fold-left (lambda (sum x) (+ sum (* x x))) 0.0 q))))
        (new Vec4h
          (x (f64->f32 (/ (list-ref q 1) l)))
          (y (f64->f32 (/ (list-ref q 2) l)))
          (z (f64->f32 (/ (list-ref q 3) l)))
          (w (f64->f32 (/ (list-ref q 0) l))))))

    ;; The colors of the coefficients, from degree 0: coefficient k > 0 of
    ;; channel c is the file's f_rest at c times the coefficients a channel
    ;; has above degree 0, plus k - 1.

    (define (coefficients (float (Fn I64 → F32)) (p Properties)) (→ (List F32))
      (let ((above (quotient (length (● p rest)) 3)))
        (append (map float (● p dc))
                (concatenate (map (lambda (k)
                                    (map
                                     (lambda (c) (float (list-ref (● p rest) (+ (* c above) k))))
                                     (iota 3)))
                                  (iota above))))))

    ;; ---- Writing a file ----

    ;; A cloud as training keeps it, each array a row a gaussian of
    ;; little-endian F32s, nothing activated: whether the row is a
    ;; gaussian, 1 or 0; its center; its log standard deviations; its
    ;; quaternion x, y, z, w, of any length; its opacity's logit; and its
    ;; harmonics' coefficients a degree, the 1, 3, 5 and 7 of them each
    ;; red, green and blue. The reference's file holds the same values,
    ;; so they are written as they are.
    (record Trained
      ((live Bytes)
       (centers Bytes)
       (scales Bytes)
       (rotations Bytes)
       (opacities Bytes)
       (dc Bytes)
       (degree1 Bytes)
       (degree2 Bytes)
       (degree3 Bytes)))

    ;; One of a trained cloud's arrays, and where each float of its row
    ;; goes among a vertex's.
    (record Column
      ((floats Bytes)
       (places (Array I64))))

    ;; A vertex's floats: the center, a normal, the degree-0 color, 15
    ;; higher coefficients a channel, the opacity, the scales and the
    ;; quaternion.
    (define vertex-floats (→ I64) 62)

    (define (written-names) (→ (List String))
      (let ((numbered
             (lambda (prefix n) (map (lambda (k) (string-append prefix (repr k))) (iota n)))))
        (concatenate (list (list "x" "y" "z" "nx" "ny" "nz")
                           (numbered "f_dc_" 3)
                           (numbered "f_rest_" 45)
                           (list "opacity")
                           (numbered "scale_" 3)
                           (numbered "rot_" 4)))))

    (define (written-header (count I64)) (→ Bytes)
      (let ((lines (concatenate
                    (list (list "ply"
                                "format binary_little_endian 1.0"
                                (string-append "element vertex " (repr count)))
                          (map (lambda (name) (string-append "property float " name))
                               (written-names))
                          (list "end_header" "")))))
        (list->array (map (lambda (char) (i32->u8 (char->i32 char)))
                          (string->list (string-join lines "\n"))))))

    ;; The columns of a trained cloud. The file's f_rest holds red's 15
    ;; coefficients above degree 0, then green's, then blue's, and degree
    ;; d's 2 d + 1 follow the d² - 1 of the degrees below it, so its
    ;; coefficient j of channel c is f_rest 15 c + d² - 1 + j, vertex float
    ;; 9 more. A quaternion's w goes first. No column names the normal's
    ;; floats, 3 to 5, which stay the zeros the file is made of.
    (define (ply-columns (cloud Trained)) (→ (List Column))
      (let ((column (lambda (floats places)
                      (new Column (floats floats) (places (list->array places)))))
            (higher (lambda (d)
                      (concatenate (map (lambda (j)
                                          (map (lambda (c) (+ 8 (+ (* 15 c) (+ (* d d) j))))
                                               (iota 3)))
                                        (iota (+ 1 (* 2 d))))))))
        (list (column (● cloud centers) (list 0 1 2))
              (column (● cloud dc) (list 6 7 8))
              (column (● cloud degree1) (higher 1))
              (column (● cloud degree2) (higher 2))
              (column (● cloud degree3) (higher 3))
              (column (● cloud opacities) (list 54))
              (column (● cloud scales) (list 55 56 57))
              (column (● cloud rotations) (list 59 60 61 58)))))

    (define (live? (cloud Trained) (i I64)) (→ Bool)
      (not (= (u8->i32 (array-ref (● cloud live) (+ (* 4 i) 3))) 0)))

    (define (live-count (cloud Trained)) (→ I64)
      (let loop ((i 0) (count 0))
        (if (< i (quotient (array-length (● cloud live)) 4))
            (loop (+ i 1) (if (live? cloud i) (+ count 1) count))
            count)))

    ;; The file of a trained cloud's live gaussians, in their order: its
    ;; header, which says how many, then each one's floats.
    (define (write-ply (cloud Trained)) (→ Bytes)
      (let* ((count (live-count cloud))
             (head (written-header count))
             (ply-columns (ply-columns cloud)))
        (let ((file (make-array (+ (array-length head) (* count (* 4 vertex-floats)))
                                (i32->u8 0))))
          (array-copy! file 0 head 0 (array-length head))
          (let loop ((i 0) (at (array-length head)))
            (cond ((>= i (quotient (array-length (● cloud live)) 4)) file)
                  ((live? cloud i)
                   (for-each (lambda (column) (place! file at column i)) ply-columns)
                   (loop (+ i 1) (+ at (* 4 vertex-floats))))
                  (else (loop (+ i 1) at)))))))

    ;; Row `i` of a column, each float where it goes in the vertex at `at`.
    (define (place! (file Bytes) (at I64) (column Column) (i I64)) (→ Unit)
      (let ((width (array-length (● column places))))
        (let loop ((k 0))
          (when (< k width)
            (array-copy! file
                         (+ at (* 4 (array-ref (● column places) k)))
                         (● column floats)
                         (* 4 (+ (* i width) k))
                         4)
            (loop (+ k 1))))))

    ))
