;; The splats viewer's two renderers, compared at the views a scene was
;; photographed from: the quads of (snail shell graphics splat), and the
;; renderer training descends through, rendered for viewing by
;; (snail shell graphics splat-train). Each frame's compute pass and render
;; pass are timed on the device, and each view's two images are compared
;; by PSNR. On Node, whose device times are not rounded:
;;
;;   ./snail-scheme run --target node src/apps/splats/compare.scm \
;;     cloud=bicycle.ply views=8 width=1237
;;
;; The scene is Mip-NeRF 360's bicycle, as (datasets mipnerf360 bicycle)
;; links it: its cameras and images, in whose frame the cloud stands, and
;; its photographs at a quarter of their size. Each view is drawn `width`
;; pixels wide at its photograph's aspect, with the principal point at the
;; center, as the quads take it; both renderers are first drawn once,
;; untimed, as their pipelines are made then. When the views are the
;; photographs' size, as they are by default, each renderer's image is
;; compared with its photograph too; `profile=1` times each of the
;; training renderer's steps alone.
(import
 (snail core base)
 (only (snail core io)
       Host
       Arguments
       Fs
       Standard-Output
       Io-Error
       command-line
       write-line
       any-length
       expect-file
       read-binary-file)
 (only (snail shell resource) Host-Resources read-resource)
 (only (snail shell math) log)
 (snail shell gpu)
 (snail shell graphics pod)
 (only (snail shell graphics splat-train)
       Colmap-Camera
       Colmap-Image
       Splat-View
       camera-sized
       encode-splat-view
       image-center
       image-rotation
       make-splat-view
       present-splat-view
       read-cameras
       read-images
       release-splat-view
       render
       view-entries
       write-view-camera)
 (only (snail shell graphics splat)
       Splat-Camera
       Splats
       draw-splats
       make-splats
       read-ply
       release-splats
       sort-splats
       write-cloud)
 (only (snail shell tensor lower) profile-program)
 (only (datasets mipnerf360 bicycle) files photographs))

(legacy-mutation)

;; ---- Settings ----

;; The value of `name=value` among the arguments.
(define (setting (arguments Arguments) (name String)) (→ (Option String))
  (let ((prefix (string-append name "=")))
    (match (find (lambda (word)
                   (string-prefix? prefix word))
                 (list-tail (command-line arguments) 1))
      ((Some word) (Some (substring word (string-length prefix) (string-length word))))
      ((None) (None)))))

(define (required (arguments Arguments) (name String)) (→ String)
  (match (setting arguments name)
    ((Some value) value)
    ((None) (panic (string-append "compare: name the " name ", as " name "=PATH")))))

(define (number (arguments Arguments) (name String) (otherwise I64)) (→ I64)
  (match (setting arguments name)
    ((Some value)
     (match (string->i64 value)
       ((Some n) n)
       ((None) (panic (string-append "compare: " name " is not a whole number")))))
    ((None) otherwise)))

(define (told (what String) (result (Result T String))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err why) (panic (string-append "compare: " what ": " why)))))

;; ---- Views ----

;; `count` of the images, evenly through them.
(define (evenly (images (List Colmap-Image)) (count I64)) (→ (List Colmap-Image))
  (let ((step (max 1 (quotient (length images) count))))
    (map (lambda (k) (list-ref images (* k step)))
         (iota (min count (quotient (+ (length images) (- step 1)) step))))))

(define (camera-of (cameras (List Colmap-Camera)) (image Colmap-Image)) (→ Colmap-Camera)
  (match (find (lambda (camera) (= (● camera id) (● image camera))) cameras)
    ((Some camera) camera)
    ((None) (panic (string-append "compare: no camera for " (● image name))))))

;; The quad path's camera at a photograph's pose. COLMAP's rotation rows
;; are right, down and forward; the view's are right, up and backward, so
;; its second and third rows and translations are COLMAP's negated.
(define (pose-camera (image Colmap-Image) (camera Colmap-Camera)) (→ Splat-Camera)
  (let* ((r (image-rotation image))
         (t (● image translation))
         (sign (lambda (i) (if (= i 0) 1.0 -1.0)))
         (column (lambda (j)
                   (new Vec4f
                     (x (f64->f32 (list-ref r j)))
                     (y (f64->f32 (* -1.0 (list-ref r (+ 3 j)))))
                     (z (f64->f32 (* -1.0 (list-ref r (+ 6 j)))))
                     (w 0.0))))
         (eye (image-center image)))
    (new Splat-Camera
      (view (new Mat4x4f
              (x (column 0))
              (y (column 1))
              (z (column 2))
              (w (new Vec4f
                   (x (f64->f32 (list-ref t 0)))
                   (y (f64->f32 (* (sign 1) (list-ref t 1))))
                   (z (f64->f32 (* (sign 2) (list-ref t 2))))
                   (w 1.0)))))
      (eye (new Vec4f
             (x (f64->f32 (list-ref eye 0)))
             (y (f64->f32 (list-ref eye 1)))
             (z (f64->f32 (list-ref eye 2)))
             (w 1.0)))
      (focal (new Vec2f (x (f64->f32 (● camera fx))) (y (f64->f32 (● camera fy)))))
      (viewport (new Vec2f (x (i64->f32 (● camera width))) (y (i64->f32 (● camera height))))))))

;; ---- Frames ----

;; A frame's two passes' seconds on the device, and its image read back,
;; rows `pitch` bytes apart.
(record Drawn
  ((compute F64)
   (draw F64)
   (pixels Bytes)))

;; The target, and the buffer its image is read back through.
(record Target
  ((texture Gpu-Texture)
   (readback Gpu-Buffer)
   (width I64)
   (height I64)
   (pitch I64)))

(define (target-of (gpu Host-Gpu) (width I64) (height I64)) (→ Target) (! IO)
  (let ((pitch (* 256 (quotient (+ (* 4 width) 255) 256))))
    (new Target
      (texture (create-texture gpu (new Texture-Descriptor
                                     (label "compare")
                                     (width (i64->i32 width))
                                     (height (i64->i32 height))
                                     (layers 1)
                                     (mips 1)
                                     (format (Rgba8-Unorm))
                                     (usage (list (Render-Attachment) (Texture-Copy-Src))))))
      (readback (create-buffer gpu (new Buffer-Descriptor
                                     (label "compare/readback")
                                     (size (i64->i32 (* pitch height)))
                                     (usage (list (Map-Read) (Copy-Dst))))))
      (width width)
      (height height)
      (pitch pitch))))

;; The splats drawn as quads, and by the training renderer.

(define (quads (gpu Host-Gpu) (splats Splats) (camera Splat-Camera) (target Target))
  (→ Drawn)
  (! IO Suspend)
  (let* ((queries (create-query-set gpu (new Query-Set-Descriptor (label "quads") (count 4))))
         (encoder (create-command-encoder gpu))
         (compute (begin-timed-compute-pass gpu encoder (writes queries 0))))
    (sort-splats gpu compute splats camera)
    (end-compute-pass gpu compute)
    (let ((pass (begin-timed-render-pass gpu encoder (cleared gpu target) (writes queries 2))))
      (draw-splats gpu pass splats)
      (end-pass gpu pass))
    (timed-frame gpu encoder queries target)))

(define (tiles (gpu Host-Gpu) (view Splat-View) (camera Splat-Camera) (target Target))
  (→ Drawn)
  (! IO Suspend)
  (let* ((queries (create-query-set gpu (new Query-Set-Descriptor (label "tiles") (count 4))))
         (encoder (create-command-encoder gpu))
         (compute (begin-timed-compute-pass gpu encoder (writes queries 0))))
    (write-view-camera gpu view camera)
    (encode-splat-view gpu compute view)
    (end-compute-pass gpu compute)
    (let ((pass (begin-timed-render-pass gpu encoder (cleared gpu target) (writes queries 2))))
      (present-splat-view gpu pass view)
      (end-pass gpu pass))
    (timed-frame gpu encoder queries target)))

(define (writes (queries Gpu-Query-Set) (k I32)) (→ Timestamp-Writes)
  (new Timestamp-Writes (query-set queries) (beginning k) (end (+ k 1))))

(define (cleared (gpu Host-Gpu) (target Target)) (→ Render-Pass-Descriptor) (! IO)
  (new Render-Pass-Descriptor
    (colors (list (Some (new Color-Attachment
                          (resolve (None))
                          (view (view-of gpu (● target texture) 1))
                          (load (Clear (new Color (red 0.0) (green 0.0) (blue 0.0) (alpha 1.0))))
                          (store #t)))))
    (depth (None))))

;; The frame's image copied out, the encoder submitted, and the times and
;; the image read.
(define (timed-frame (gpu Host-Gpu)
                     (encoder Gpu-Command-Encoder)
                     (queries Gpu-Query-Set)
                     (target Target))
  (→ Drawn) (! IO Suspend)
  (copy-texture-to-buffer gpu encoder
                          (whole-texture (● target texture))
                          (● target readback)
                          0
                          (i64->i32 (● target pitch))
                          (i64->i32 (● target width))
                          (i64->i32 (● target height)))
  (let ((times (submit-timed gpu encoder queries 4)))
    (destroy gpu (Query-Set-Object queries))
    (new Drawn
      (compute (elapsed-seconds times 0 1))
      (draw (elapsed-seconds times 2 3))
      (pixels (read-buffer gpu (● target readback)
                           0
                           (i64->i32 (* (● target pitch) (● target height))))))))

;; ---- Agreement ----

;; The PSNR of one image against the other over red, green and blue.
(define (psnr (a Bytes) (b Bytes) (target Target)) (→ F64)
  (let* ((width (● target width))
         (height (● target height))
         (squared (let loop ((y 0) (x 0) (total 0.0))
                    (cond ((= y height) total)
                          ((= x width) (loop (+ y 1) 0 total))
                          (else (loop y
                                      (+ x 1)
                                      (+ total
                                         (pixel-error a b (+ (* y (● target pitch)) (* 4 x))))))))))
    (* 10.0 (/ (log (/ (* 255.0 (* 255.0 (i64->f64 (* 3 (* width height))))) (max squared 1e-9)))
               (log 10.0)))))

(define (pixel-error (a Bytes) (b Bytes) (at I64)) (→ F64)
  (fold-left (lambda (total k)
               (let ((d (i32->f64
                         (- (u8->i32 (array-ref a (+ at k))) (u8->i32 (array-ref b (+ at k)))))))
                 (+ total (* d d))))
             0.0
             (iota 3)))

;; ---- Comparing ----

;; A view: its photograph's name, the quad path's camera at its pose, and
;; the photograph's pixels, rows as far apart as the target's, when the
;; photograph is the target's size.
(record Pose
  ((name String)
   (camera Splat-Camera)
   (photo (Option Bytes))))

;; A file of the scene, by its path in it.
(define (scene-file (resources Host-Resources) (path String)) (→ Bytes) (! IO Suspend)
  (match (find (lambda (file) (= (● file first) path)) files)
    ((Some file) (read-resource resources (● file second)))
    ((None) (panic (string-append "compare: the scene has no file " path)))))

;; A photograph decoded and read back as the target's image is, when it is
;; the target's size.
(define (photograph (resources Host-Resources) (gpu Host-Gpu) (path String) (target Target))
  (→ (Option Bytes)) (! IO Suspend)
  (match (decode-image gpu (scene-file resources path))
    ((Some image)
     (if (and (= (i32->i64 (● image width)) (● target width))
              (= (i32->i64 (● image height)) (● target height)))
         (Some (read-back gpu image target))
         (begin (destroy gpu (Texture-Object (● image texture))) (None))))
    ((None) (panic (string-append "compare: " path " is no image")))))

(define (read-back (gpu Host-Gpu) (image Image) (target Target)) (→ Bytes) (! IO Suspend)
  (let ((encoder (create-command-encoder gpu)))
    (copy-texture-to-buffer gpu encoder
                            (whole-texture (● image texture))
                            (● target readback)
                            0
                            (i64->i32 (● target pitch))
                            (● image width)
                            (● image height))
    (submit gpu (list (finish gpu encoder)))
    (destroy gpu (Texture-Object (● image texture)))
    (read-buffer gpu
                 (● target readback)
                 0
                 (i64->i32 (* (● target pitch) (● target height))))))

(define (milliseconds (seconds F64)) (→ String)
  (f64->string (/ (round (* seconds 1000000.0)) 1000.0)))

(define (decibels (value F64)) (→ String) (f64->string (/ (round (* value 100.0)) 100.0)))

(define (median (values (List F64))) (→ F64)
  (list-ref (list-sort < values) (quotient (length values) 2)))

(define (mean (values (List F64))) (→ F64)
  (/ (fold-left + 0.0 values) (i64->f64 (length values))))

;; What one view gave: each renderer's frame, the PSNR between their
;; images, and each one's against the photograph.
(record Compared
  ((quads Drawn)
   (tiles Drawn)
   (between F64)
   (photographed (Option (Pair F64 F64)))))

;; Each view drawn both ways, after drawing both once, and the medians
;; and means; with `profile`, the training renderer's twelve slowest
;; steps.
(define (compare (out Standard-Output) (gpu Host-Gpu) (splats Splats)
                 (view Splat-View)
                 (poses (List Pose))
                 (target Target)
                 (profile Bool))
  (→ Unit) (! IO Suspend)
  (quads gpu splats (● (list-ref poses 0) camera) target)
  (tiles gpu view (● (list-ref poses 0) camera) target)
  (when profile (profiled out gpu view))
  (let* ((rows (map (lambda (pose) (compared out gpu splats view pose target)) poses))
         (ms (lambda (f) (milliseconds (median (map f rows))))))
    (ok-or-panic (write-line out (string-append "median: quads "
                                                (ms (lambda (r) (● r quads compute)))
                                                " + "
                                                (ms (lambda (r) (● r quads draw)))
                                                " ms, tiles "
                                                (ms (lambda (r) (● r tiles compute)))
                                                " + "
                                                (ms (lambda (r) (● r tiles draw)))
                                                " ms; mean PSNR between "
                                                (decibels
                                                 (mean (map (lambda (r) (● r between)) rows)))
                                                (photographed-means rows))))))

(define (photographed-means (rows (List Compared))) (→ String)
  (let ((against (concatenate (map (lambda (r)
                                     (match (● r photographed)
                                       ((Some pair) (list pair))
                                       ((None) (Nil))))
                                   rows))))
    (if (null? against)
        ""
        (string-append ", against the photographs: quads "
                       (decibels (mean (map (lambda (pair) (● pair first)) against)))
                       ", tiles "
                       (decibels (mean (map (lambda (pair) (● pair second)) against)))))))

;; One view drawn both ways, and its line written: each renderer's
;; compute and render passes in milliseconds, the PSNRs, and the tile
;; entries binning asked for.
(define (compared (out Standard-Output)
                  (gpu Host-Gpu)
                  (splats Splats)
                  (view Splat-View)
                  (pose Pose)
                  (target Target))
  (→ Compared) (! IO Suspend)
  (let* ((q (quads gpu splats (● pose camera) target))
         (t (tiles gpu view (● pose camera) target))
         (row (new Compared
                (quads q)
                (tiles t)
                (between (psnr (● q pixels) (● t pixels) target))
                (photographed (match (● pose photo)
                                ((Some photo)
                                 (Some (Pair (psnr (● q pixels) photo target)
                                             (psnr (● t pixels) photo target))))
                                ((None) (None)))))))
    (ok-or-panic (write-line out (string-append (● pose name)
                                                ": quads " (milliseconds (● q compute))
                                                " + " (milliseconds (● q draw))
                                                " ms, tiles " (milliseconds (● t compute))
                                                " + " (milliseconds (● t draw))
                                                " ms; PSNR between " (decibels (● row between))
                                                (photographed-means (list row))
                                                "; entries " (repr (view-entries gpu view)))))
    row))

;; The training renderer's steps timed one pass each, as `profile-program`
;; does: their count and total, and the twelve slowest.
(define (profiled (out Standard-Output) (gpu Host-Gpu) (view Splat-View)) (→ Unit) (! IO Suspend)
  (let ((times (list-sort (lambda (a b) (> (● a second) (● b second)))
                          (profile-program gpu (● view program)))))
    (ok-or-panic (write-line out (string-append "tiles profiled: "
                                                (repr (length times))
                                                " steps, "
                                                (milliseconds
                                                 (fold-left +
                                                            0.0
                                                            (map (lambda (t) (● t second)) times)))
                                                " ms")))
    (for-each (lambda (t)
                (ok-or-panic (write-line out
                                         (string-append "  "
                                                        (milliseconds (● t second))
                                                        " ms "
                                                        (first-line (● t first))))))
              (take times (min 12 (length times))))))

(define (first-line (text String)) (→ String)
  (match (string-index text #\newline)
    ((Some at) (substring text 0 at))
    ((None) text)))

;; The views, `views` of them evenly through the scene's images, each with
;; its photograph when that is the target's size.
(define (poses-of (arguments Arguments) (resources Host-Resources) (gpu Host-Gpu) (target Target))
  (→ (List Pose)) (! IO Suspend)
  (let* ((cameras (told "cameras" (read-cameras (scene-file resources "sparse/0/cameras.bin"))))
         (images (evenly (told "images" (read-images (scene-file resources "sparse/0/images.bin")))
                         (number arguments "views" 8))))
    (map (lambda (image)
           (new Pose
             (name (● image name))
             (camera (pose-camera image
                                  (camera-sized (camera-of cameras image)
                                                (● target width)
                                                (● target height))))
             (photo (photograph resources
                                gpu
                                (string-append photographs "/" (● image name))
                                target))))
         images)))

;; The target's height at `width`, rounded, as a dataset's smaller
;; photographs are: the first camera's aspect.
(define (height-at (resources Host-Resources) (width I64)) (→ I64) (! IO Suspend)
  (let ((camera
         (list-ref (told "cameras" (read-cameras (scene-file resources "sparse/0/cameras.bin")))
                   0)))
    (quotient (+ (* width (● camera height)) (quotient (● camera width) 2)) (● camera width))))

(define (main (arguments Arguments)
              (fs Fs)
              (resources Host-Resources)
              (out Standard-Output)
              (host Host))
  (→ Unit) (! IO Suspend)
  (let ((gpu (host-gpu host)))
    (request-device gpu)
    (let* ((cloud (told "cloud"
                        (read-ply (let ((file (required arguments "cloud")))
                                    (expect-file (read-binary-file fs file any-length) file))
                                  0)))
           (width (number arguments "width" 1237))
           (target (target-of gpu width (height-at resources width)))
           (poses (poses-of arguments resources gpu target))
           (splats (make-splats gpu "compare" (Rgba8-Unorm) (● cloud count) 1)))
      (write-cloud gpu splats 0 cloud)
      (ok-or-panic (write-line out (string-append (repr (● cloud count))
                                                  " gaussians, "
                                                  (repr (● target width))
                                                  "x"
                                                  (repr (● target height)))))
      (let ((view (make-splat-view gpu splats
                                   (Rgba8-Unorm)
                                   (● target width)
                                   (● target height)
                                   (* 4 (● cloud count)))))
        (compare out
                 gpu
                 splats
                 view
                 poses
                 target
                 (match (setting arguments "profile") ((Some _) #t) ((None) #f)))
        (release-splat-view gpu view)
        (release-splats gpu splats)))))
