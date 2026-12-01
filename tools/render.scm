;; Render a PNG with the same forward renderer as the browser, without a window.
;; ./snail-scheme run --target node tools/render.scm scene=model.glb output=preview.png
(import
 (snail core base)
 (snail core io)
 (snail shell json)
 (snail shell math)
 (snail shell gpu)
 (snail shell png)
 (snail shell graphics pod)
 (snail shell graphics forward)
 (snail shell graphics gltf)
 (prefix (snail shell graphics renderer) api:)
 (only (snail shell graphics fly) fly-over fly-camera))

(legacy-mutation)

(define (setting (args Arguments) (key String) (fallback String)) (→ String)
  (let* ((prefix (string-append key "=")) (n (string-length prefix)))
    (match (find (lambda (s) (and (>= (string-length s) n) (= prefix (substring s 0 n))))
                 (list-tail (command-line args) 1))
      ((Some arg) (substring arg n (string-length arg)))
      (_ fallback))))
(define (number (args Arguments) (key String) (default I64) (lo I64) (hi I64)) (→ I64)
  (match (string->i64 (setting args key (repr default)))
    ((Some n)
     (if (and (>= n lo) (<= n hi))
         n
         (panic (string-append key " outside " (repr lo) ".." (repr hi)))))
    (_ (panic (string-append key " must be an integer")))))
(define (coordinate (x Json)) (→ F32)
  (match x ((Json-Integer n) (f64->f32 (i64->f64 n))) ((Json-Number n) (f64->f32 n))
         (_ (panic "camera coordinates must be numbers"))))
(define (point (text String)) (→ Vec3f)
  (match (string->json (string-append "[" text "]"))
    ((Some (Json-Array xs))
     (unless (= (length xs) 3) (panic "camera positions need x,y,z"))
     (new Vec3f
       (x (coordinate (list-ref xs 0)))
       (y (coordinate (list-ref xs 1)))
       (z (coordinate (list-ref xs 2)))))
    (_ (panic "camera positions need x,y,z"))))

(define (read-model (r (api:Renderer Host-Gpu)) (fs Fs) (path String))
  (→ (api:Handle api:Mesh-Resource)) (! IO Suspend)
  (let ((read (lambda ((paths (List String)))
                (→ (List Bytes)) (! IO Suspend)
                (map (lambda (p) (expect-file (read-binary-file fs p any-length) p)) paths))))
    (match (attempt-reading (lambda () (api:create-scene-mesh! r "scene" read (Model-Node path))))
      ((Ok h) h) ((Err why) (panic why)))))

(define (sky-source (path String) (minute I64)) (→ Sky-Source)
  (if (= path "")
      (Baked-Sky
       (cond ((< minute 300) 3) ((< minute 600) 0) ((< minute 960) 1) ((< minute 1150) 2) (else 3)))
      (Panorama path)))
(define (sky-bytes (fs Fs) (sky Sky-Source)) (→ Bytes) (! IO Suspend)
  (match sky
    ((Baked-Sky p) (daylight-bytes p))
    ((Panorama path)
     (match (read-hdr (expect-file (read-binary-file fs path any-length) path))
       ((Ok hdr) (hdr-bytes hdr))
       ((Err why) (panic why))))))
;; A baked sky's time of day shines its key light; a panorama has none.
(define (sky-light (sky Sky-Source)) (→ (List api:Shining))
  (match sky
    ((Baked-Sky p) (let ((d (daylight p)))
                     (list (new api:Shining
                             (light "sun")
                             (direction (● d direction))
                             (irradiance (● d color))
                             (disc (● d disc))))))
    ((Panorama _) (Nil))))

(define (real-setting (args Arguments) (key String) (default F64)) (→ F32)
  (match (string->json (setting args key (repr default))) ((Some n) (coordinate n))
         (_ (panic (string-append key " must be a finite number")))))

;; Each duration ends when the last submitted draw finishes. Readback and
;; encoding are separate from timing. All iterations reuse the same scene.
(define (benchmark (gpu Host-Gpu) (r (api:Renderer Host-Gpu)) (view api:Renderer-Frame)
                   (clock Host-Clock) (started I64) (fs Fs) (path String)) (→ Unit) (! IO Suspend)
                   (let* ((now (lambda () (monotonic-nanoseconds clock)))
                          (frame (lambda () (let ((start (now)))
                                              (api:render! r view)
                                              (work-done gpu)
                                              (/ (i64->f64 (- (now) start)) 1e9)))))
                     (work-done gpu)
                     (let* ((setup (/ (i64->f64 (- (now) started)) 1e9))
                            (warmup (frame)) (times (map (lambda (_) (repr (frame))) (iota 5))))
                       (let ((file (string-append path ".json")))
                         (expect-file (write-text-file fs file (string-append "{\"setupSeconds\":"
                                                                              (repr setup)
                                                                              ",\"warmupSeconds\":"
                                                                              (repr warmup)
                                                                              ",\"renderSeconds\":["
                                                                              (string-join times
                                                                                           ",")
                                                                              "]}")
                                                       (Create-Or-Replace))
                                      file)))))

;; One instance of the mesh under the sky, as the arguments frame it.
(define (configured-frame (args Arguments) (bounds (Pair (List F64) (List F64))) (sky Sky-Source))
  (→ api:Renderer-Frame)
  (let* ((w (i64->i32 (number args "width" 960 1 16384)))
         (h (i64->i32 (number args "height" 540 1 16384)))
         (msaa (i64->i32 (number args "msaa" 1 1 4)))
         (eye (setting args "eye" ""))
         (target (setting args "target" ""))
         (fov (real-setting args "fov" 0.8))
         (brdf (setting args "brdf" "pbr")) (aspect (/ (i32->f64 w) (i32->f64 h))))
    (unless (and (> fov 0.0) (< fov 3.14159)) (panic "invalid field of view"))
    (unless (if (= eye "") (= target "") (not (= target "")))
      (panic "supply eye and target together"))
    (let ((camera (if (= eye "")
                      (fly-camera (fly-over (● bounds first) (● bounds second)) aspect)
                      (camera-3d (point eye)
                                 (point target)
                                 (Pinhole-Range (f32->f64 fov) 0.05 32000.0)
                                 aspect))))
      (api:Renderer-Frame-cascade-set
       (api:Renderer-Frame-shading-set
        (api:Renderer-Frame-shining-set
         (api:renderer-frame camera w h msaa (real-setting args "exposure" 1.0) (Photographic) "sky"
                             (list (new api:Draw
                                     (mesh "scene")
                                     (bones (list identity-bone))
                                     (frames (list 0)))))
         (sky-light sky))
        (cond ((= brdf "pbr") (Metallic-Roughness))
              ((= brdf "blinn-phong") (Blinn-Phong))
              (else (panic "invalid brdf"))))
       (i64->i32 (number args "cascade" -1 -1 2))))))

;; The scene's sky and its sun, which casts shadows unless the arguments
;; say otherwise.
(define (light-scene! (args Arguments) (fs Fs) (r (api:Renderer Host-Gpu)) (sky Sky-Source))
  (→ Unit) (! IO Suspend)
  (let ((shadows (setting args "shadows" "on")))
    (api:create-directional-light! r "sun" (cond ((= shadows "on") (Some 1024))
                                                 ((= shadows "off") (None))
                                                 (else (panic "invalid shadows"))))
    (api:create-sky! r "sky" (sky-bytes fs sky))
    (unit)))

(define (limit-of (args Arguments)) (→ (Option I64))
  (if (= (setting args "commands" "") "")
      (None)
      (Some (number args "commands" 0 0 2147483647))))

;; The arguments' scene drawn, or the recording made and drawn again.
(define (drawn! (args Arguments)
                (fs Fs)
                (gpu Host-Gpu)
                (clock Host-Clock)
                (r (api:Renderer Host-Gpu)))
  (→ Unit) (! IO Suspend)
  (let ((replay (setting args "replay" ""))
        (timing (setting args "timing" ""))
        (started (monotonic-nanoseconds clock)))
    (if (= replay "")
        (let* ((model (setting args "scene" ""))
               (_ (when (= model "") (panic "supply scene=PATH or replay=TRACE")))
               (mesh (read-model r fs model))
               (sky (sky-source (setting args "environment" "") (number args "minute" 1040 0 1439)))
               (f (configured-frame args (api:mesh-bounds mesh) sky)))
          (light-scene! args fs r sky)
          (when (and (>= (● f cascade) 0) (not (= (setting args "linear" "") "")))
            (panic "linear output needs a shaded frame"))
          (if (= timing "")
              (begin (api:render! r f) (unit))
              (benchmark gpu r f clock started fs timing)))
        (begin
          (unless (and (= (setting args "scene" "") "")
                       (= (setting args "environment" "") ""))
            (panic "renderer recordings contain their own meshes and lighting"))
          (ok-or-panic
           (call-with-input-file fs replay
                                 (lambda (in)
                                   (attempt-reading (lambda ()
                                                      (api:replay! r
                                                                   (buffered-reader in)
                                                                   (limit-of args))
                                                      (unit))))))))))

(define (run-renderer (args Arguments)
                      (fs Fs)
                      (out Standard-Output)
                      (gpu Host-Gpu)
                      (clock Host-Clock)
                      (port (Option api:Recording)))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (let* ((r (api:make-renderer gpu port))
         (_ (drawn! args fs gpu clock r))
         (path (setting args "output" "render.png"))
         (linear (setting args "linear" ""))
         (timing (setting args "timing" ""))
         (size (api:renderer-size r))
         (w (● size first)) (h (● size second)))
    (when (and (> w 0) (= timing ""))
      (expect-file
       (write-binary-file fs path (rgba->png w h (read-rgba gpu (api:renderer-output r) w h)))
       path))
    (unless (= linear "")
      (expect-file (write-binary-file fs linear (read-linear gpu (api:renderer-forward r))) linear))
    (api:release-renderer! r)
    (write-line out (if (= w 0) "Replay stopped before the first draw."
                        (string-append (if (= timing "")
                                           path
                                           (string-append timing ".json"))
                                       " · " (repr w) "×" (repr h))))))

(define (main (args Arguments) (fs Fs) (out Standard-Output) (host Host) (clock Host-Clock))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((gpu (host-gpu host)) (record (setting args "record" "")))
    (request-device gpu)
    (cond ((= record "") (run-renderer args fs out gpu clock (None)))
          ((= record (setting args "replay" ""))
           (panic "input and output trace must be different files"))
          (else
           (call-with-output-file fs
             record
             (lambda (port)
               (run-renderer args fs out gpu clock (Some (api:recording-to port)))))))))
