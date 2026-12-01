;; Graphics checks shared by Node and the page. Each renders or computes
;; on the host device and reads its result back.
(define-library (gpu-test device)
  (export
   device-checks
   buffer-named
   texture-named
   texels
   two-texels)
  (import
   (snail core base)
   (snail core io)
   (snail shell resource)
   (snail core task)
   (snail shell gpu)
   (snail shell graphics pod)
   (only (snail shell graphics gltf) Invalid-Gltf Tile shape-gltf default-material)
   (snail shell graphics forward)
   (only (snail shell game rigid-body) v3)
   (prefix (snail shell graphics renderer) api:)
   (snail shell graphics kernel)
   (only (snail shell graphics splat)
         Gaussian
         Splat-Camera
         Splats
         draw-splats
         make-splats
         pack-cloud
         sort-splats
         splat-camera
         write-cloud
         write-transforms)
   (only (snail shell graphics splat-train)
         Splat-View
         encode-splat-view
         make-splat-view
         present-splat-view
         release-splat-view
         render
         write-view-camera)
   (only (snail shell graphics forward shaders) water-shader)
   (gpu-test forward)
   (gpu-test shaders))
  (begin

    ;; ---- Checks ----

    (define (device-checks (gpu Host-Gpu) (out Standard-Output) (resources Host-Resources))
      (→ (Result Unit Io-Error)) (! IO Suspend)
      (handle Invalid-Gltf ((invalid-gltf (lambda (why) (panic why))))
              (result-let* ((_ (write-line out (forward-material-check gpu resources)))
                            (_ (write-line out
                                           (string-append "decoded: "
                                                          (texels (decoded-texels gpu)))))
                            (_ (write-line out
                                           (string-append "scene: "
                                                          (texels (scene-frame gpu (Neutral))))))
                            (_ (write-line out
                                           (string-append "filmic: "
                                                          (texels (scene-frame gpu (Filmic))))))
                            (_ (write-line out
                                           (string-append "photographic: "
                                                          (texels
                                                           (scene-frame gpu (Photographic))))))
                            (_ (write-line out (string-append "squares: " (words (squares gpu)))))
                            (_ (write-line out
                                           (string-append "water normals: "
                                                          (words (compute-words gpu
                                                                                (string-append
                                                                                 water-shader
                                                                                 water-probe)
                                                                                "water_main"
                                                                                4
                                                                                1)))))
                            (_ (write-line out (string-append "scan: " (scan-frame gpu))))
                            (_ (write-line out (string-append "sort: " (sort-frame gpu))))
                            (_ (let ((splatted (splat-frames gpu)))
                                 (result-let* ((_ (write-line out
                                                              (string-append "splats: "
                                                                             (texels (● splatted
                                                                                        first))))))
                                   (write-line out
                                               (string-append "turned: "
                                                              (texels (● splatted second)))))))
                            (_ (let ((viewed (viewed-frames gpu)))
                                 (result-let* ((_ (write-line out
                                                              (string-append "viewed splats: "
                                                                             (texels
                                                                              (● viewed first))))))
                                   (write-line out
                                               (string-append "viewed turned: "
                                                              (texels (● viewed second))))))))
                (write-line out (string-append "timed: " (timed-pass gpu))))))

    ;; ---- Objects ----

    (define (buffer-named (gpu Host-Gpu) (name String) (size I32) (usage (List Buffer-Usage)))
      (→ Gpu-Buffer) (! IO)
      (create-buffer gpu (new Buffer-Descriptor (label name) (size size) (usage usage))))

    (define (texture-named (gpu Host-Gpu) (name String) (width I32) (height I32))
      (→ Gpu-Texture)
      (! IO)
      (create-texture gpu (new Texture-Descriptor
                            (label name)
                            (width width)
                            (height height)
                            (layers 1)
                            (mips 1)
                            (format (Rgba8-Unorm))
                            (usage (list (Render-Attachment) (Texture-Copy-Src))))))

    ;; A red texel beside a green one, as a PNG.
    (define two-texels (→ Bytes)
      #u8(137 80
              78
              71
              13
              10
              26
              10
              0
              0
              0
              13
              73
              72
              68
              82
              0
              0
              0
              2
              0
              0
              0
              1
              8
              6
              0
              0
              0
              244
              34
              127
              138
              0
              0
              0
              14
              73
              68
              65
              84
              120
              156
              99
              248
              207
              192
              240
              31
              4
              1
              16
              248
              3
              253
              78
              149
              193
              111
              0
              0
              0
              0
              73
              69
              78
              68
              174
              66
              96 130))

    ;; The PNG's texels as the host decodes them: the browser, or
    ;; @napi-rs/canvas on Node.
    (define (decoded-texels (gpu Host-Gpu)) (→ Bytes) (! IO Suspend)
      (match (decode-image gpu two-texels)
        ((Some image)
         (let ((readback (buffer-named gpu "image-readback" 256 (list (Map-Read) (Copy-Dst))))
               (encoder (create-command-encoder gpu)))
           (copy-texture-to-buffer gpu encoder
                                   (whole-texture (● image texture))
                                   readback
                                   0
                                   256
                                   2
                                   1)
           (submit gpu (list (finish gpu encoder)))
           (let ((read (read-buffer gpu readback 0 8)))
             (destroy gpu (Buffer-Object readback))
             (destroy gpu (Texture-Object (● image texture)))
             read)))
        ((None) (panic "the two texels did not decode"))))

    (define (texels (bytes Bytes)) (→ String)
      (string-join (map (lambda (byte) (repr (u8->i32 byte))) (array->list bytes)) " "))

    ;; ---- Scenes ----

    ;; Two tiles seen straight down through a parallel lens by the forward
    ;; renderer, at an exposure of 0.6, in the white furnace, and brought
    ;; into a 4x4 target by each tone curve and FXAA: the left one glowing
    ;; red, its own color unlit, and the right one white under only the
    ;; furnace's light. The edge between them is straight down the target,
    ;; along which FXAA blends nothing.

    (define (look (r F32) (g F32) (b F32) (glow F32)) (→ Material-Frame)
      (new Material-Frame
        (tint (new Vec4f (x r) (y g) (z b) (w 1.0)))
        (region (new Vec4f (x 0.0) (y 0.0) (z 1.0) (w 1.0)))
        (light (new Vec4f (x glow) (y 0.0) (z 0.0) (w 0.0)))))

    (define (tile-at (x F32)) (→ Mat4x4f)
      (new Mat4x4f
        (x (new Vec4f (x 1.0) (y 0.0) (z 0.0) (w 0.0)))
        (y (new Vec4f (x 0.0) (y 1.0) (z 0.0) (w 0.0)))
        (z (new Vec4f (x 0.0) (y 0.0) (z 2.0) (w 0.0)))
        (w (new Vec4f (x x) (y 0.0) (z 0.0) (w 1.0)))))

    (define (looking-down (x F32)) (→ Camera-3D)
      (camera-3d (new Vec3f (x x) (y 5.0) (z 0.0))
                 (new Vec3f (x x) (y 0.0) (z 0.0))
                 (Parallel 2.0)
                 1.0))

    (define (scene-frame (gpu Host-Gpu) (curve Tone)) (→ Bytes) (! IO Suspend Invalid-Gltf)
      (let* ((r (api:make-renderer gpu (None)))
             (none (lambda ((_ (List String))) (→ (List Bytes)) (Nil)))
             (tile (shape-gltf (Tile) (list default-material) 0))
             (palette (api:create-gltf-palette! r
                                                tile
                                                none
                                                (Some
                                                 (list (list (look 1.0 0.0 0.0 1.0)
                                                             (look 1.0 1.0 1.0 0.0)))))))
        (api:create-mesh! r "tile" tile none palette (None))
        (api:create-sky! r "sky" furnace-bytes)
        (api:render! r (api:renderer-frame (looking-down 0.0) 4 4 1 0.6 curve "sky"
                                           (list (new api:Draw (mesh "tile")
                                                      (bones (list (tile-at -0.5) (tile-at 0.5)))
                                                      (frames (list 0 1))))))
        (let ((read (subarray (read-rgba gpu (api:renderer-output r) 4 4) 0 16)))
          (api:release-renderer! r)
          read)))

    ;; 1 to 100, squared by 64-wide workgroups, two of them, and the first
    ;; four and the last read back.

    (define (squares (gpu Host-Gpu)) (→ Bytes) (! IO Suspend)
      (let ((bytes (compute-words gpu square "square_main" 100 2)))
        (array-append (subarray bytes 0 16) (subarray bytes 396 400))))

    (define (compute-words (gpu Host-Gpu) (source String) (entry String) (count I64) (groups I32))
      (→ Bytes) (! IO Suspend)
      (let* ((module (create-shader-module gpu
                                           (new Shader-Module-Descriptor
                                             (label entry)
                                             (code source))))
             (pipeline (compute-kernel gpu module entry entry))
             (size (* 4 (i64->i32 count)))
             (numbers (buffer-named gpu entry size (list (Storage) (Copy-Src) (Copy-Dst))))
             (readback (buffer-named gpu "words-readback" size (list (Map-Read) (Copy-Dst))))
             (group (kernel-group gpu pipeline 0 entry (list (Buffer-Entry 0 numbers 0 0))))
             (encoder (create-command-encoder gpu)) (pass (begin-compute-pass gpu encoder)))
        (write-buffer gpu
                      numbers
                      0
                      (pack (shape) (map (lambda (n) (+ 1 (i64->i32 n))) (iota count))))
        (set-compute-pipeline gpu pass pipeline)
        (set-compute-bind-group gpu pass 0 group)
        (dispatch-workgroups gpu pass groups 1 1)
        (end-compute-pass gpu pass)
        (copy-buffer-to-buffer gpu encoder numbers 0 readback 0 size)
        (submit gpu (list (finish gpu encoder)))
        (let ((bytes (read-buffer gpu readback 0 size)))
          (for-each (lambda (object) (destroy gpu object))
                    (list (Buffer-Object readback) (Buffer-Object numbers) (Bind-Group-Object group)
                          (Compute-Pipeline-Object pipeline) (Module-Object module)))
          bytes)))

    (define (words (bytes Bytes)) (→ String)
      (string-join (map (lambda (index)
                          (repr (fold-left (lambda (value byte)
                                             (+ (* value 256)
                                                (u8->i32
                                                 (array-ref bytes (+ (* 4 index) (- 3 byte))))))
                                           0
                                           (iota 4))))
                        (iota (quotient (array-length bytes) 4)))
                   " "))

    ;; ---- Scans, sorts and splats ----

    (define (storage-buffer (gpu Host-Gpu) (name String) (count I64)) (→ Gpu-Buffer) (! IO)
      (buffer-named gpu name (i64->i32 (* 4 count)) (list (Storage) (Copy-Src) (Copy-Dst))))

    ;; The buffer's first `count` numbers, read back.

    (define (read-numbers (gpu Host-Gpu) (buffer Gpu-Buffer) (count I64)) (→ Bytes) (! IO Suspend)
      (let ((readback
             (buffer-named gpu
                           "numbers-readback"
                           (i64->i32 (* 4 count))
                           (list (Map-Read) (Copy-Dst))))
            (encoder (create-command-encoder gpu)))
        (copy-buffer-to-buffer gpu encoder buffer 0 readback 0 (i64->i32 (* 4 count)))
        (submit gpu (list (finish gpu encoder)))
        (let ((bytes (read-buffer gpu readback 0 (i64->i32 (* 4 count)))))
          (destroy gpu (Buffer-Object readback))
          bytes)))

    ;; Number `index` of the bytes, unsigned.

    (define (number-at (bytes Bytes) (index I64)) (→ I64)
      (fold-left (lambda (value byte)
                   (+ (* value 256)
                      (i32->i64 (u8->i32 (array-ref bytes (+ (* 4 index) (- 3 byte)))))))
                 0
                 (iota 4)))

    ;; i mod 3 for each of 300,000 numbers, scanned in three levels: the sum
    ;; before index 3q + r is 3q, and 1 more when r is 2.

    (define (scanned-before (index I64)) (→ I64)
      (+ (* 3 (quotient index 3)) (if (= (remainder index 3) 2) 1 0)))

    (define (scan-frame (gpu Host-Gpu)) (→ String) (! IO Suspend)
      (let* ((count 300000)
             (numbers (storage-buffer gpu "scanned" count))
             (scan (make-scan gpu "test" numbers count))
             (encoder (create-command-encoder gpu))
             (pass (begin-compute-pass gpu encoder)))
        (write-buffer gpu numbers
                      0
                      (pack (shape)
                            (map (lambda (i) (i64->i32 (remainder i 3))) (iota count))))
        (dispatch-scan gpu pass scan)
        (end-compute-pass gpu pass)
        (submit gpu (list (finish gpu encoder)))
        (let ((bytes (read-numbers gpu numbers count)))
          (string-append (string-join (map (lambda (index) (repr (number-at bytes index)))
                                           (list 0 1 2 3 511 512 513 262144 299999))
                                      " ")
                         (if (every?
                              (lambda (index) (= (number-at bytes index) (scanned-before index)))
                              (iota count))
                             " all"
                             " wrong")))))

    ;; 5,000 keys of 12 varying high bits, so many are equal and many are at
    ;; least 2^31, sorted with their indices as values.

    (define (test-key (index I64)) (→ I64)
      (* (quotient (modulo (* (+ index 1) 2654435761) 4294967296) 1048576) 1048576))

    (define (as-i32 (value I64)) (→ I32)
      (i64->i32 (if (>= value 2147483648) (- value 4294967296) value)))

    (define (sort-frame (gpu Host-Gpu)) (→ String) (! IO Suspend)
      (let* ((count 5000)
             (keys (storage-buffer gpu "sort-keys" count))
             (values (storage-buffer gpu "sort-values" count))
             (lane (new Sort-Lane (keys keys) (values values)))
             (sorter (make-sorter gpu "test" lane lane count 32 (None)))
             (encoder (create-command-encoder gpu))
             (pass (begin-compute-pass gpu encoder)))
        (write-buffer gpu
                      keys
                      0
                      (pack (shape) (map (lambda (i) (as-i32 (test-key i))) (iota count))))
        (write-buffer gpu values 0 (pack (shape) (map i64->i32 (iota count))))
        (dispatch-sort gpu pass sorter)
        (end-compute-pass gpu pass)
        (submit gpu (list (finish gpu encoder)))
        (sort-verdict (read-numbers gpu keys count) (read-numbers gpu values count) count)))

    ;; Whether each key is its value's, the keys ascend, equal keys keep their
    ;; values ascending, and every value appears once.

    (define (sort-verdict (keys Bytes) (values Bytes) (count I64)) (→ String)
      (let ((ordered (lambda (i)
                       (let ((a (number-at keys i)) (b (number-at keys (+ i 1))))
                         (or (< a b)
                             (and (= a b) (< (number-at values i) (number-at values (+ i 1)))))))))
        (string-join
         (list (if (every? (lambda (i) (= (number-at keys i) (test-key (number-at values i))))
                           (iota count))
                   "paired"
                   "unpaired")
               (if (every? ordered (iota (- count 1))) "sorted stable" "unsorted")
               (if (= (fold-left + 0 (map (lambda (i) (number-at values i)) (iota count)))
                      (quotient (* count (- count 1)) 2))
                   "permutation"
                   "lost"))
         " ")))

    ;; Three gaussians seen from z = 5 onto a 16x16 texture: a red one at the
    ;; origin, three times as wide as it is tall; a small green one moved by
    ;; its transform 2 nearer the eye, in front of it; and a blue one moved 1.5
    ;; to the right and 0.5 nearer, in front of the red one's edge, so no two
    ;; are at one depth, where the quads and the training renderer would
    ;; order them differently. The texels at 3.5 pixels left of the center,
    ;; the center, 4.5 right and 3.5 above, then again with the red one's
    ;; transform turned a quarter about z, which stands it up.

    (define (gaussian (scale Vec3f) (transform I32)) (→ Gaussian)
      (new Gaussian
        (position (new Vec3f (x 0.0) (y 0.0) (z 0.0)))
        (transform transform)
        (rotation (new Vec4h (x 0.0) (y 0.0) (z 0.0) (w 1.0)))
        (scale-opacity (new Vec4h (x (● scale x)) (y (● scale y)) (z (● scale z)) (w 1.0)))))

    ;; Degree-0 coefficients for a color: (color - 0.5) / C0.
    (define (flat (r F32) (g F32) (b F32)) (→ (List Vec3f))
      (let ((c (lambda (x) (/ (- x 0.5) 0.2820948))))
        (list (new Vec3f (x (c r)) (y (c g)) (z (c b))))))

    (define (moved (x F32) (z F32)) (→ Mat4x4f)
      (new Mat4x4f
        (x (new Vec4f (x 1.0) (y 0.0) (z 0.0) (w 0.0)))
        (y (new Vec4f (x 0.0) (y 1.0) (z 0.0) (w 0.0)))
        (z (new Vec4f (x 0.0) (y 0.0) (z 1.0) (w 0.0)))
        (w (new Vec4f (x x) (y 0.0) (z z) (w 1.0)))))

    (define quarter-turn
      (→ Mat4x4f)
      (new Mat4x4f
        (x (new Vec4f (x 0.0) (y 1.0) (z 0.0) (w 0.0)))
        (y (new Vec4f (x -1.0) (y 0.0) (z 0.0) (w 0.0)))
        (z (new Vec4f (x 0.0) (y 0.0) (z 1.0) (w 0.0)))
        (w (new Vec4f (x 0.0) (y 0.0) (z 0.0) (w 1.0)))))

    (define splats-camera
      (→ Splat-Camera)
      (splat-camera (new Vec3f (x 0.0) (y 0.0) (z 5.0))
                    (new Vec3f (x 0.0) (y 0.0) (z 0.0))
                    (new Vec3f (x 0.0) (y 1.0) (z 0.0))
                    1.0
                    16
                    16))

    (define (splat-texels (gpu Host-Gpu) (splats Splats) (target Gpu-Texture) (readback Gpu-Buffer))
      (→ Bytes) (! IO Suspend)
      (let ((encoder (create-command-encoder gpu)))
        (let ((pass (begin-compute-pass gpu encoder)))
          (sort-splats gpu pass splats splats-camera)
          (end-compute-pass gpu pass))
        (let ((pass (begin-render-pass gpu encoder (cleared (view-of gpu target 1) black))))
          (draw-splats gpu pass splats)
          (end-pass gpu pass))
        (four-texels gpu encoder target readback)))

    ;; The four texels the splat checks read, once the encoder is submitted.
    (define (four-texels (gpu Host-Gpu)
                         (encoder Gpu-Command-Encoder)
                         (target Gpu-Texture)
                         (readback Gpu-Buffer))
      (→ Bytes) (! IO Suspend)
      (copy-texture-to-buffer gpu encoder (whole-texture target) readback 0 256 16 16)
      (submit gpu (list (finish gpu encoder)))
      (let ((bytes (read-buffer gpu readback 0 4096)))
        (array-concatenate (map (lambda (texel)
                                  (subarray bytes
                                            (+ (* 256 (● texel second)) (* 4 (● texel first)))
                                            (+ (* 256 (● texel second))
                                               (* 4 (+ (● texel first) 1)))))
                                (list (Pair 4 8)
                                      (Pair 8 8)
                                      (Pair 12 8)
                                      (Pair 8 4))))))

    (define (three-splats (gpu Host-Gpu)) (→ Splats) (! IO)
      ;; Straddle the projection's 256-wide workgroup boundary. Dropping the
      ;; final partial group changes the green and blue pixels.
      (let ((splats (make-splats gpu "test" (Rgba8-Unorm) 258 3)))
        (write-cloud gpu splats
                     255
                     (pack-cloud (list (gaussian (new Vec3f (x 0.9) (y 0.3) (z 0.3)) 0)
                                       (gaussian (new Vec3f (x 0.2) (y 0.2) (z 0.2)) 2)
                                       (gaussian (new Vec3f (x 0.3) (y 0.3) (z 0.3)) 1))
                                 (list (flat 1.0 0.0 0.0) (flat 0.0 1.0 0.0) (flat 0.0 0.0 1.0))))
        (write-transforms gpu splats (list (moved 0.0 0.0) (moved 1.5 0.5) (moved 0.0 2.0)))
        splats))

    ;; Each frame drawn by `draw`, under the transforms, then with the red
    ;; one's turned.
    (define (posed-frames (gpu Host-Gpu) (splats Splats) (draw (Fn → Bytes ! IO Suspend)))
      (→ (Pair Bytes Bytes))
      (! IO Suspend)
      (let ((level (draw)))
        (write-transforms gpu splats (list quarter-turn))
        (Pair level (draw))))

    (define (splat-frames (gpu Host-Gpu)) (→ (Pair Bytes Bytes)) (! IO Suspend)
      (let ((splats (three-splats gpu))
            (target (texture-named gpu "splats" 16 16))
            (readback (buffer-named gpu "splats-readback" 4096 (list (Map-Read) (Copy-Dst)))))
        (posed-frames gpu splats (lambda () (splat-texels gpu splats target readback)))))

    ;; The same, drawn by the training renderer.

    (define (viewed-frames (gpu Host-Gpu)) (→ (Pair Bytes Bytes)) (! IO Suspend)
      (let* ((splats (three-splats gpu))
             (view (make-splat-view gpu splats (Rgba8-Unorm) 16 16 64))
             (target (texture-named gpu "viewed" 16 16))
             (readback (buffer-named gpu "viewed-readback" 4096 (list (Map-Read) (Copy-Dst))))
             (frames
              (posed-frames gpu splats (lambda () (viewed-texels gpu view target readback)))))
        (release-splat-view gpu view)
        frames))

    (define (viewed-texels (gpu Host-Gpu)
                           (view Splat-View)
                           (target Gpu-Texture)
                           (readback Gpu-Buffer))
      (→ Bytes) (! IO Suspend)
      (let ((encoder (create-command-encoder gpu)))
        (write-view-camera gpu view splats-camera)
        (let ((pass (begin-compute-pass gpu encoder)))
          (encode-splat-view gpu pass view)
          (end-compute-pass gpu pass))
        (let ((pass (begin-render-pass gpu encoder (cleared (view-of gpu target 1) black))))
          (present-splat-view gpu pass view)
          (end-pass gpu pass))
        (four-texels gpu encoder target readback)))

    ;; ---- Timestamps ----

    ;; A render pass that clears a texture, timed as it begins and as it
    ;; ends. A time on the device need only be plausible here: at least
    ;; none and under a second.
    (define (timed-pass (gpu Host-Gpu)) (→ String) (! IO Suspend)
      (let* ((target (texture-named gpu "timed" 4 4))
             (queries
              (create-query-set gpu (new Query-Set-Descriptor (label "timed") (count 2))))
             (encoder (create-command-encoder gpu))
             (pass (begin-timed-render-pass gpu encoder
                                            (cleared (view-of gpu target 1) red)
                                            (new Timestamp-Writes
                                              (query-set queries)
                                              (beginning 0)
                                              (end 1)))))
        (end-pass gpu pass)
        (let ((seconds (elapsed-seconds (submit-timed gpu encoder queries 2) 0 1)))
          (destroy gpu (Query-Set-Object queries))
          (destroy gpu (Texture-Object target))
          (if (and (>= seconds 0.0) (< seconds 1.0))
              "a render pass between 0 and 1 seconds"
              (f64->string seconds)))))

    (define (cleared (view Gpu-Texture-View) (color Color)) (→ Render-Pass-Descriptor)
      (new Render-Pass-Descriptor
        (colors (list (Some (new Color-Attachment
                              (resolve (None))
                              (view view)
                              (load (Clear color))
                              (store #t)))))
        (depth (None))))

    (define red (→ Color) (new Color (red 1.0) (green 0.0) (blue 0.0) (alpha 1.0)))

    (define black (→ Color) (new Color (red 0.0) (green 0.0) (blue 0.0) (alpha 1.0)))
    ))
