;; Splats: gaussian splatting through (snail shell graphics splat), flown
;; through with the mouse and keys. The page opens on three turning rings
;; ((apps splats rings)). A scene trained by 3D Gaussian Splatting, the
;; .ply file its reference implementation writes, takes their place:
;; dropped on the page, picked with O, or named by the page's query,
;; `?cloud=ADDRESS`.
;;
;; Such a scene stands in its reconstruction's frame, which has no up of
;; its own, so the cameras that photographed it say which way is up:
;; COLMAP's `images.bin`, among the files chosen or at `&poses=ADDRESS`.
;; The cloud is turned upright by its row of the transforms table, and
;; the view starts at the first camera. Without poses, up is COLMAP's own
;; -y, and the view starts back from the middle of the cloud. Files that
;; cannot be shown leave the view as it was, and the page says why.
;;
;; Every two seconds the console reports the frame rate and, where the
;; device has timestamps, the time of the compute and presentation passes.
(import
 (snail core base)
 (only (snail shell dom page) Page-Dom)
 (only (snail shell files page) Page-File-Picker)
 (only (snail shell fetch page) Page-Fetch)
 (snail core io)
 (only (snail shell app) next-event Frame-Event Input-Event Files-Event Key-Down)
 (only (snail shell page) Host-Events report-ready)
 (only (snail shell fetch) fetch-all-bytes page-address)
 (only (snail shell dom) document-root set-text)
 (snail shell files)
 (snail shell gpu)
 (snail shell graphics pod)
 (only (snail shell graphics gltf) uri-path unreadable attempt-reading)
 (only (snail shell graphics splat-train)
       Colmap-Image
       Splat-View
       encode-splat-view
       image-center
       image-rotation
       make-splat-view
       poses-up
       present-splat-view
       read-images
       release-splat-view
       view-entries
       write-view-camera)
 (only (snail shell graphics splat)
       Cloud
       Splats
       cloud-center
       make-splats
       read-ply
       release-splats
       splat-camera
       write-cloud
       write-transforms)
 (snail shell graphics fly)
 (apps splats rings))

;; ---- The view ----

;; The splats on the device and their view at the canvas's size. The rings
;; turn each frame, while a file's cloud keeps its initial pose.
(record Shown
  ((splats Splats)
   (turned (Option F64))
   (entries I64)
   (view (Option Splat-View))))

;; Binning stores a 32-bit key and id per entry in separate buffers.
(define (entry-limit (info Device-Info)) (→ I64)
  (quotient (i32->i64 (● info storage-binding-size)) 4))

(define (showing (splats Splats) (turned (Option F64)) (limit I64)) (→ Shown)
  (new Shown
    (splats splats)
    (turned turned)
    (entries (min limit (* 4 (● splats capacity))))
    (view (None))))

;; The page's events, each answered with the next view. The view, the fly
;; and the frame count are what change from one event to the next; what
;; the loop reaches the page through, it is handed once.
(define (view-loop (events Host-Events)
                   (dom Page-Dom)
                   (picker Page-File-Picker)
                   (fetch Page-Fetch)
                   (out Standard-Output)
                   (gpu Host-Gpu)
                   (info Device-Info)
                   (shown Shown)
                   (fly Fly))
  (→ Unit)
  (let ((limit (entry-limit info)))
    (let loop ((shown shown) (fly fly) (timing (Pair 0 0)))
      (match (next-event events)
        ((Frame-Event elapsed)
         (let* ((canvas (current-texture gpu))
                (shown (turning gpu shown elapsed))
                (fitted (fit-view gpu shown canvas (● info format)))
                (view (● fitted first))
                (fly (flown fly elapsed))
                (timing (counted timing elapsed))
                (due (>= (● timing second) 2000)))
           (if due
               (reported out gpu view canvas fly timing info)
               (submit-frame gpu view canvas fly))
           (let* ((drawn (Shown-view-set shown (Some view)))
                  (next (if (or due (● fitted second)) (check-room gpu drawn view limit) drawn)))
             (work-done gpu)
             (match (● next view) ((Some _) (report-ready events)) ((None) (unit)))
             (loop next fly (if due (Pair 0 0) timing)))))
        ((Input-Event (Key-Down 111 _))
         (open-picker picker (Some-Files))
         (loop shown fly timing))
        ((Input-Event input) (loop shown (steered fly input) timing))
        ((Files-Event _)
         (match (opened dom fetch out gpu shown fly limit (chosen-files picker))
           ((Pair shown fly) (loop shown fly timing))))
        (_ (loop shown fly timing))))))

;; The rings posed where `elapsed` more milliseconds turn them.
(define (turning (gpu Host-Gpu) (shown Shown) (elapsed I32)) (→ Shown)
  (match (● shown turned)
    ((Some seconds)
     (let ((now (+ seconds (/ (i32->f64 elapsed) 1000.0))))
       (write-transforms gpu (● shown splats) (ring-poses now))
       (Shown-turned-set shown (Some now))))
    ((None) shown)))

;; Reuse a view at this size. The second result says whether it is new.
(define (fit-view (gpu Host-Gpu) (shown Shown) (canvas Image) (format Texture-Format))
  (→ (Pair Splat-View Bool))
  (let ((width (i32->i64 (● canvas width))) (height (i32->i64 (● canvas height))))
    (match (● shown view)
      ((Some view)
       (if (and (= (● view width) width) (= (● view height) height))
           (Pair view #f)
           (begin
             (release-splat-view gpu view)
             (submit gpu (Nil))
             (fit-view gpu (Shown-view-set shown (None)) canvas format))))
      ((None)
       (Pair (make-splat-view gpu (● shown splats) format width height (● shown entries)) #t)))))

;; A new view or a timing sample also tells us how many entries we need.
;; If binning overflowed, release this view before allocating a larger one
;; on the next frame.
(define (check-room (gpu Host-Gpu) (shown Shown) (view Splat-View) (limit I64)) (→ Shown)
  (let ((room (● shown entries)))
    (if (>= room limit)
        shown
        (let ((needed (view-entries gpu view)))
          (if (<= needed room)
              shown
              (begin
                (release-splat-view gpu view)
                (submit gpu (Nil))
                (Shown-view-set (Shown-entries-set shown (min limit (max needed (* 2 room))))
                                (None))))))))

;; Draw the view, timing the compute and presentation passes if requested.
(define (frame (gpu Host-Gpu)
               (view Splat-View)
               (canvas Image)
               (fly Fly)
               (queries (Option Gpu-Query-Set)))
  (→ Gpu-Command-Encoder)
  (let* ((camera (splat-camera (fly-eye fly)
                               (fly-target fly)
                               (new Vec3f (x 0.0) (y 1.0) (z 0.0))
                               fly-fov
                               (● canvas width)
                               (● canvas height)))
         (encoder (create-command-encoder gpu))
         (compute (compute-pass gpu encoder queries)))
    (write-view-camera gpu view camera)
    (encode-splat-view gpu compute view)
    (end-compute-pass gpu compute)
    (let ((pass (canvas-pass gpu encoder canvas queries)))
      (present-splat-view gpu pass view)
      (end-pass gpu pass))
    encoder))

(define (submit-frame (gpu Host-Gpu) (view Splat-View) (canvas Image) (fly Fly)) (→ Unit)
  (submit gpu (list (finish gpu (frame gpu view canvas fly (None))))))

(define (compute-pass (gpu Host-Gpu) (encoder Gpu-Command-Encoder) (queries (Option Gpu-Query-Set)))
  (→ Gpu-Compute-Pass)
  (match queries
    ((Some q)
     (begin-timed-compute-pass gpu
                               encoder
                               (new Timestamp-Writes (query-set q) (beginning 0) (end 1))))
    ((None) (begin-compute-pass gpu encoder))))

;; The canvas, cleared to the background.
(define (canvas-pass (gpu Host-Gpu)
                     (encoder Gpu-Command-Encoder)
                     (canvas Image)
                     (queries (Option Gpu-Query-Set)))
  (→ Gpu-Render-Pass)
  (let ((descriptor (new Render-Pass-Descriptor
                      (colors (list (Some (new Color-Attachment
                                            (resolve (None))
                                            (view (view-of gpu (● canvas texture) 1))
                                            (load (Clear (new Color
                                                           (red 0.02)
                                                           (green 0.02)
                                                           (blue 0.03)
                                                           (alpha 1.0))))
                                            (store #t)))))
                      (depth (None)))))
    (match queries
      ((Some q)
       (begin-timed-render-pass gpu encoder
                                descriptor
                                (new Timestamp-Writes (query-set q) (beginning 2) (end 3))))
      ((None) (begin-render-pass gpu encoder descriptor)))))

;; Frames and milliseconds since the last report.
(define (counted (timing (Pair I32 I32)) (elapsed I32)) (→ (Pair I32 I32))
  (Pair (+ 1 (● timing first)) (+ elapsed (● timing second))))

;; Every two seconds, the frames and milliseconds since the last report,
;; and, where the device has timestamps, this frame's two passes' times
;; on it. A page's times are rounded to 100 μs.
(define (reported (out Standard-Output)
                  (gpu Host-Gpu)
                  (view Splat-View)
                  (canvas Image)
                  (fly Fly)
                  (timing (Pair I32 I32))
                  (info Device-Info))
  (→ Unit)
  (let ((line
         (string-append "frames: " (repr (● timing first)) " in " (repr (● timing second)) " ms")))
    (if (member? "timestamp-query" (● info features))
        (let* ((queries
                (create-query-set gpu (new Query-Set-Descriptor (label "frame") (count 4))))
               (times (submit-timed gpu (frame gpu view canvas fly (Some queries)) queries 4)))
          (destroy gpu (Query-Set-Object queries))
          (ok-or-panic (write-line out (string-append line
                                                      "; on the device "
                                                      (milliseconds (elapsed-seconds times 0 1))
                                                      " + "
                                                      (milliseconds (elapsed-seconds times 2 3))
                                                      " ms"))))
        (begin
          (submit-frame gpu view canvas fly)
          (ok-or-panic (write-line out line))))))

(define (milliseconds (seconds F64)) (→ String)
  (f64->string (/ (round (* seconds 100000.0)) 100.0)))

;; A cloud on the device, with `rows` rows of transforms to pose it by.
(define (standing (gpu Host-Gpu) (cloud Cloud) (rows I64)) (→ Splats)
  (let ((splats (make-splats gpu "cloud" (● cloud count) rows)))
    (write-cloud gpu splats 0 cloud)
    splats))

;; ---- The files chosen ----

;; A cloud, and the poses of the cameras that photographed it when the
;; files hold them.
(record Scene
  ((cloud Cloud)
   (poses (List Colmap-Image))))

;; The view of the files chosen, upright, the fly at the scene's start;
;; or the view as it was, and why, when they cannot be shown. Everything
;; is read before the device is touched, so files refused leave nothing
;; on it, and the splats shown are let go only once theirs can follow.
(define (opened (dom Page-Dom)
                (fetch Page-Fetch)
                (out Standard-Output)
                (gpu Host-Gpu)
                (shown Shown)
                (fly Fly)
                (limit I64)
                (files (List Chosen)))
  (→ (Pair Shown Fly))
  (set-text dom (document-root dom) "Loading…")
  (match (attempt-reading (lambda () (chosen fetch files)))
    ((Ok scene)
     (match (● shown view)
       ((Some view) (release-splat-view gpu view))
       ((None) (unit)))
     (release-splats gpu (● shown splats))
     (say dom out (string-append (repr (● (● scene cloud) count)) " gaussians"))
     (let ((turn (upright (poses-up (● scene poses))))
           (splats (standing gpu (● scene cloud) 1)))
       (write-transforms gpu splats (list (pose turn 0.0 0.0 0.0)))
       (Pair (showing splats (None) limit) (start-of scene turn))))
    ((Err why)
     (say dom out why)
     (Pair shown fly))))

;; What the page says beside the view, and the console with it.
(define (say (dom Page-Dom) (out Standard-Output) (message String)) (→ Unit)
  (set-text dom (document-root dom) message)
  (ok-or-panic (write-line out message)))

;; The scene among the files: its cloud, the first .ply, and its poses,
;; an `images.bin` if there is one. Only those two are fetched, together.
(define (chosen (fetch Page-Fetch) (files (List Chosen))) (→ Scene)
  (let ((ending (lambda (suffix) (find (lambda (file) (suffix? (● file path) suffix)) files))))
    (match (ending ".ply")
      ((Some cloud)
       (match (ending "images.bin")
         ((Some poses)
          (let ((bytes (fetched fetch (list (● cloud address) (● poses address)))))
            (scene-of (● cloud path)
                      (list-ref bytes 0)
                      (told (● poses path) (read-images (list-ref bytes 1))))))
         ((None)
          (scene-of (● cloud path) (list-ref (fetched fetch (list (● cloud address))) 0) (Nil)))))
      ((None) (unreadable (string-append "no .ply among " (repr (length files)) " files"))))))

(define (scene-of (path String) (bytes Bytes) (poses (List Colmap-Image))) (→ Scene)
  (let ((cloud (told path (read-ply bytes 0))))
    (when (= (● cloud count) 0) (unreadable (string-append path ": no gaussians")))
    (new Scene (cloud cloud) (poses poses))))

;; What a file read as, or the refusal that names it.
(define (told (path String) (result (Result T String))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err why) (unreadable (string-append path ": " why)))))

;; The bytes at each address, fetched together.
(define (fetched (fetch Page-Fetch) (addresses (List String))) (→ (List Bytes))
  (map (lambda (reply)
         (match reply
           ((Ok bytes) bytes)
           ((Err why) (unreadable why))))
       (fetch-all-bytes fetch addresses)))

(define (suffix? (text String) (suffix String)) (→ Bool)
  (and (>= (string-length text) (string-length suffix))
       (=
        (substring text (- (string-length text) (string-length suffix)) (string-length text))
        suffix)))

;; ---- Where the view starts ----

;; `m`, column by column, applied to `v`.
(define (turned (m (List F64)) (v (List F64))) (→ (List F64))
  (map (lambda (row)
         (fold-left +
                    0.0
                    (map (lambda (k) (* (list-ref m (+ (* 3 k) row)) (list-ref v k))) (iota 3))))
       (iota 3)))

;; Where the view of a scene turned by `turn` starts: at its first
;; camera, looking where it looked, at a speed that suits where the
;; cameras stood; or, without cameras, back from the middle of the cloud.
;; Whatever places the fly is turned as the cloud is.
(define (start-of (scene Scene) (turn (List F64))) (→ Fly)
  (match (● scene poses)
    ((Cons camera _)
     (fly-toward (over (map (lambda (image) (turned turn (image-center image))) (● scene poses)))
                 (turned turn (image-center camera))
                 (turned turn (list-tail (image-rotation camera) 6))))
    ((Nil) (over (map (lambda (center) (turned turn center)) (centers (● scene cloud)))))))

;; Up to 2,000 of a cloud's centers, evenly through it.
(define (centers (cloud Cloud)) (→ (List (List F64)))
  (let ((step (+ 1 (quotient (● cloud count) 2000))))
    (map (lambda (k) (cloud-center cloud (* k step))) (iota (quotient (● cloud count) step)))))

;; A fly over the box that holds the middle half of the points along
;; each axis: a trained scene's far background, and a few gaussians
;; farther still, would otherwise set its distance and speed.
(define (over (points (List (List F64)))) (→ Fly)
  (let* ((sorted (map (lambda (axis)
                        (list-sort < (map (lambda (point) (list-ref point axis)) points)))
                      (iota 3)))
         (quarter (quotient (length points) 4))
         (at (lambda (k) (map (lambda (values) (list-ref values k)) sorted))))
    (fly-over (at quarter) (at (- (- (length points) 1) quarter)))))

;; ---- The page ----

;; The value the query gives `name`, from after `name=` up to the next
;; `&`, unescaped.
(define (parameter (address String) (name String)) (→ (Option String))
  (match (string-search address (string-append name "=") 0)
    ((Some at)
     (let ((rest (substring address (+ at (+ 1 (string-length name))) (string-length address))))
       (Some (uri-path (match (string-index rest #\&)
                         ((Some end) (substring rest 0 end))
                         ((None) rest))))))
    ((None) (None))))

;; The files the query names, each at its address: `cloud` and `poses`.
(define (query-files (address String)) (→ (List Chosen))
  (concatenate (map (lambda (name)
                      (match (parameter address name)
                        ((Some file) (list (new Chosen (path file) (address file))))
                        ((None) (Nil))))
                    (list "cloud" "poses"))))

(define (main (events Host-Events)
              (dom Page-Dom)
              (picker Page-File-Picker)
              (fetch Page-Fetch)
              (out Standard-Output)
              (gpu Host-Gpu))
  (→ Unit)
  (let* ((info (request-device gpu))
         (limit (entry-limit info))
         (rings (showing (standing gpu (rings) 3) (Some 0.0) limit))
         (over-rings (fly-over (list -2.5 -1.0 -2.5) (list 2.5 1.0 2.5))))
    (match (match (query-files (page-address fetch))
             ((Nil) (Pair rings over-rings))
             (files (opened dom fetch out gpu rings over-rings limit files)))
      ((Pair shown fly) (view-loop events dom picker fetch out gpu info shown fly))))
  (unit))
