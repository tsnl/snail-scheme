;; Render a PNG with the same forward renderer as the browser, without a window.
;; ./snail-scheme run --target node tools/render.scm scene=model.glb output=preview.png
(import
 (snail core base)
 (snail core io)
 (snail shell json)
 (snail shell json read)
 (snail shell math)
 (snail shell gpu)
 (snail shell png)
 (snail shell graphics pod)
 (snail shell graphics raster)
 (only (snail shell graphics environment) read-hdr)
 (snail shell graphics forward environment)
 (snail shell graphics gltf)
 (snail shell graphics forward scene)
 (snail shell graphics forward render)
 (snail shell graphics still)
 (snail shell graphics scene)
 (snail shell graphics resources)
 (prefix (snail shell graphics renderer) api:)
 (only (snail shell graphics passes) Photographic)
 (only (snail shell graphics fly) fly-over fly-camera))

(define (setting (args Arguments) (key String) (fallback String)) (→ String)
  (let* ((prefix (string-append key "=")) (n (string-length prefix)))
    (match (find (lambda (s) (and (>= (string-length s) n) (string=? prefix (substring s 0 n))))
                 (list-tail (command-line args) 1))
      ((Some arg) (substring arg n (string-length arg)))
      (_ fallback))))
(define (number (args Arguments) (key String) (default I64) (lo I64) (hi I64)) (→ I64)
  (match (string->i64 (setting args key (show default)))
    ((Some n)
     (if (and (>= n lo) (<= n hi))
         n
         (panic (string-append key " outside " (show lo) ".." (show hi)))))
    (_ (panic (string-append key " must be an integer")))))
(define (coordinate (x Json)) (→ F32)
  (match x ((JsonInteger n) (f64->f32 (i64->f64 n))) ((JsonNumber n) (f64->f32 n))
         (_ (panic "camera coordinates must be numbers"))))
(define (point (text String)) (→ Vec3f)
  (match (string->json (string-append "[" text "]"))
    ((Some (JsonArray xs))
     (unless (= (length xs) 3) (panic "camera positions need x,y,z"))
     (new Vec3f
       (x (coordinate (list-ref xs 0)))
       (y (coordinate (list-ref xs 1)))
       (z (coordinate (list-ref xs 2)))))
    (_ (panic "camera positions need x,y,z"))))

(define (read-model (m ResourceManager) (fs Fs) (path String)) (→ (Handle MeshResource))
  (let ((read (lambda ((paths (List String)))
                (→ (List Bytes))
                (map (lambda (p) (read-bytes fs p)) paths))))
    (match (attempt-reading (lambda () (scene-mesh m read (ModelNode path))))
      ((Ok h) h) ((Err why) (panic why)))))

(define (sky-source (path String) (minute I64)) (→ SkySource)
  (if (string=? path "")
      (BakedSky
       (cond ((< minute 300) 3) ((< minute 600) 0) ((< minute 960) 1) ((< minute 1150) 2) (else 3)))
      (Panorama path)))
(define (sky-bytes (fs Fs) (sky SkySource)) (→ Bytes)
  (match sky
    ((BakedSky p) (daylight-bytes p))
    ((Panorama path)
     (match (read-hdr (read-bytes fs path)) ((Ok hdr) (hdr-bytes hdr)) ((Err why) (panic why))))))
;; A baked sky's time of day shines its key light; a panorama has none.
(define (sky-light (sky SkySource)) (→ (List api:Shining))
  (match sky
    ((BakedSky p) (let ((d (daylight p)))
                    (list (new api:Shining
                            (light "sun")
                            (direction (● d direction))
                            (irradiance (● d color))
                            (disc (● d disc))))))
    ((Panorama _) (Nil))))

(define (real-setting (args Arguments) (key String) (default F64)) (→ F32)
  (match (string->json (setting args key (show default))) ((Some n) (coordinate n))
         (_ (panic (string-append key " must be a finite number")))))

;; Each duration ends when the last submitted draw finishes. Readback and
;; encoding are separate from timing. All iterations reuse the same scene.
(define (benchmark (gpu Gpu) (r api:Renderer) (view api:RendererFrame)
                   (clock Clock) (started I64) (fs Fs) (path String)) (→ Unit)
                   (let* ((now (● clock monotonic-nanoseconds))
                          (frame (lambda () (let ((start (now)))
                                              (api:render! r view)
                                              ((● gpu work-done))
                                              (/ (i64->f64 (- (now) start)) 1e9)))))
                     ((● gpu work-done))
                     (let* ((setup (/ (i64->f64 (- (now) started)) 1e9))
                            (warmup (frame)) (times (map (lambda (_) (show (frame))) (iota 5))))
                       (write-file fs (string-append path ".json")
                                   (string-append "{\"setupSeconds\":"
                                                  (show setup)
                                                  ",\"warmupSeconds\":"
                                                  (show warmup)
                                                  ",\"renderSeconds\":["
                                                  (string-join times ",")
                                                  "]}")))))

;; One instance of the mesh under the sky, as the arguments frame it.
(define (configured-frame (args Arguments) (bounds (Pair (List F64) (List F64))) (sky SkySource))
  (→ api:RendererFrame)
  (let* ((w (i64->i32 (number args "width" 960 1 16384)))
         (h (i64->i32 (number args "height" 540 1 16384)))
         (msaa (i64->i32 (number args "msaa" 1 1 4)))
         (eye (setting args "eye" ""))
         (target (setting args "target" ""))
         (fov (real-setting args "fov" 0.8))
         (brdf (setting args "brdf" "pbr")) (aspect (/ (i32->f64 w) (i32->f64 h))))
    (unless (and (> fov 0.0) (< fov 3.14159)) (panic "invalid field of view"))
    (unless (if (string=? eye "") (string=? target "") (not (string=? target "")))
      (panic "supply eye and target together"))
    (let ((camera (if (string=? eye "")
                      (fly-camera (fly-over (● bounds first) (● bounds second)) aspect)
                      (camera-3d (point eye)
                                 (point target)
                                 (PinholeRange (f32->f64 fov) 0.05 32000.0)
                                 aspect))))
      (api:RendererFrame-cascade-set
       (api:RendererFrame-shading-set
        (api:RendererFrame-shining-set
         (api:renderer-frame camera w h msaa (real-setting args "exposure" 1.0) (Photographic) "sky"
                             (list (new api:Draw
                                     (mesh "scene")
                                     (bones (list identity-bone))
                                     (frames (list 0)))))
         (sky-light sky))
        (cond ((string=? brdf "pbr") (MetallicRoughness))
              ((string=? brdf "blinn-phong") (BlinnPhong))
              (else (panic "invalid brdf"))))
       (i64->i32 (number args "cascade" -1 -1 2))))))

;; A renderer of the scene, its sky and its sun, which casts shadows unless
;; the arguments say otherwise.
(define (scene-renderer (args Arguments)
                        (fs Fs)
                        (m ResourceManager)
                        (mesh (Handle MeshResource))
                        (sky SkySource))
  (→ Drawn)
  (let* ((shadows (setting args "shadows" "on"))
         (sun (make-directional-light m (cond ((string=? shadows "on") (Some 1024))
                                              ((string=? shadows "off") (None))
                                              (else (panic "invalid shadows")))))
         (pack (resource-pack (list (entry "scene" mesh)) (Nil) (list (entry "sun" sun))
                              (list (entry "sky" (make-sky-resource m (sky-bytes fs sky))))))
         (r (api:make-renderer m pack 1)))
    (new Drawn (renderer r) (finish (lambda () (api:release-renderer! r) (free-pack! m pack))))))

(define (limit-of (args Arguments)) (→ (Option I64))
  (if (string=? (setting args "commands" "") "")
      (None)
      (Some (number args "commands" 0 0 2147483647))))

;; The renderer that drew the last frame, and what releases it and frees
;; what it drew.
(record Drawn
  ((renderer api:Renderer)
   (finish (Fn → Unit))))
;; What drew the last frame: the arguments' scene's renderer, or the
;; recording's last pack's.
(define (drawn (args Arguments) (fs Fs) (gpu Gpu) (clock Clock) (m ResourceManager))
  (→ (Option Drawn))
  (let ((replay (setting args "replay" ""))
        (timing (setting args "timing" ""))
        (started ((● clock monotonic-nanoseconds))))
    (if (string=? replay "")
        (let* ((model (setting args "scene" ""))
               (_ (when (string=? model "") (panic "supply scene=PATH or replay=TRACE")))
               (mesh (read-model m fs model))
               (sky (sky-source (setting args "environment" "") (number args "minute" 1040 0 1439)))
               (f (configured-frame args (mesh-bounds mesh) sky))
               (d (scene-renderer args fs m mesh sky)))
          (when (and (>= (● f cascade) 0) (not (string=? (setting args "linear" "") "")))
            (panic "linear output needs a shaded frame"))
          (if (string=? timing "")
              (begin (api:render! (● d renderer) f) (unit))
              (benchmark gpu (● d renderer) f clock started fs timing))
          (Some d))
        (begin
          (unless (and (string=? (setting args "scene" "") "")
                       (string=? (setting args "environment" "") ""))
            (panic "renderer recordings contain their own meshes and lighting"))
          (match (call-with-input-file fs replay (lambda (in) (api:replay m in (limit-of args))))
            ((Some r)
             (Some (new Drawn
                     (renderer (● r renderer))
                     (finish (lambda () (api:release-replayed! m r))))))
            ((None) (None)))))))

(define (run-renderer (args Arguments) (fs Fs) (out OutputPort) (gpu Gpu) (clock Clock)
                      (port (Option OutputPort))) (→ Unit)
                      (let* ((m (make-resource-manager gpu port))
                             (r (drawn args fs gpu clock m))
                             (path (setting args "output" "render.png"))
                             (linear (setting args "linear" ""))
                             (timing (setting args "timing" ""))
                             (size (match r
                                     ((Some d) (api:renderer-size (● d renderer)))
                                     ((None) (new Pair (first 0) (second 0)))))
                             (w (● size first)) (h (● size second)))
                        (match r
                          ((Some d)
                           (when (and (> w 0) (string=? timing ""))
                             (write-bytes fs path
                                          (rgba->png w
                                                     h
                                                     (read-rgba gpu
                                                                (api:renderer-output (● d renderer))
                                                                w
                                                                h))))
                           (unless (string=? linear "")
                             (write-bytes fs
                                          linear
                                          (read-linear gpu (api:renderer-forward (● d renderer)))))
                           ((● d finish)))
                          ((None) (unit)))
                        (release-resource-manager! m)
                        (write-line out (if (= w 0) "Replay stopped before the first draw."
                                            (string-append (if (string=? timing "")
                                                               path
                                                               (string-append timing ".json"))
                                                           " · " (show w) "×" (show h))))))

(define (main (args Arguments) (fs Fs) (out OutputPort) (host Host) (clock Clock)) (→ Unit)
  (let ((gpu (host-gpu host)) (record (setting args "record" "")))
    ((● gpu request-device))
    (if (string=? record "") (run-renderer args fs out gpu clock (None))
        (begin
          (when (string=? record (setting args "replay" ""))
            (panic "input and output trace must be different files"))
          (call-with-output-file fs
            record
            (lambda (port) (run-renderer args fs out gpu clock (Some port))))))))
