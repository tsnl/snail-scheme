;; Fly through a glTF or GLB with the forward renderer. Drop files or URLs,
;; or open a file with O and a folder with Shift+O. An optional Radiance
;; panorama supplies the environment. The same inputs can be specified with
;; ?model=ADDRESS&env=ADDRESS&eye=x,y,z,yaw,pitch.
(import
 (snail core base)
 (snail core io)
 (snail shell json)
 (snail shell json read)
 (only (snail shell app)
       next-event
       Frame-Event
       Input-Event
       Files-Event
       Input
       Key-Down
       Hidden
       Save-Requested)
 (only (snail shell page) Events Page-Storage run-page)
 (only (snail shell fetch) Fetch)
 (only (snail shell dom) Dom)
 (snail shell files)
 (only (snail shell gpu) Gpu view-of View-Object Texture-Format)
 (snail shell graphics pod)
 (snail shell graphics raster)
 (only (snail shell graphics gltf) uri-path unreadable attempt-reading)
 (snail shell graphics forward scene)
 (only (snail shell graphics environment) Hdr read-hdr)
 (snail shell graphics forward environment)
 (snail shell graphics scene)
 (prefix (snail shell graphics renderer) api:)
 (snail shell graphics renderer page)
 (snail shell graphics forward render)
 (only (snail shell graphics passes) Filmic)
 (only (snail shell game rigid-body) V3 v3)
 (snail shell graphics fly))


(define (parameter (address String) (name String)) (→ (Option String))
  (let ((page (match (string-index address #\#)
                ((Some end) (substring address 0 end))
                ((None) address))))
    (match (string-index page #\?)
      ((Some at)
       (query-field (substring page (+ at 1) (string-length page)) (string-append name "=")))
      ((None) (None)))))

;; Match a whole query field before decoding its value so an escaped
;; ampersand in a model URL stays part of that URL.
(define (query-field (query String) (key String)) (→ (Option String))
  (let* ((size (string-length query)) (n (string-length key))
         (end (match (string-index query #\&) ((Some at) at) ((None) size))))
    (cond ((and (<= n end) (string=? (substring query 0 n) key))
           (Some (uri-path (substring query n end))))
          ((< end size) (query-field (substring query (+ end 1) size) key))
          (else (None)))))

;; The files the query names, each at its address: `model` and `env`.
(define (query-files (address String)) (→ (List Chosen))
  (concatenate (map (lambda (name)
                      (match (parameter address name)
                        ((Some file) (list (new Chosen (path file) (address file))))
                        ((None) (Nil))))
                    (list "model" "env"))))

;; Where the query's `eye` puts the camera: five numbers, as a JSON array
;; reads them.
(define (query-eye (address String)) (→ (Option (List F64)))
  (match (parameter address "eye")
    ((Some text)
     (match (string->json (string-append "[" text "]"))
       ((Some (Json-Array values))
        (if (= (length values) 5)
            (Some (map (lambda (value)
                         (match value
                           ((Json-Integer n) (i64->f64 n))
                           ((Json-Number n) n)
                           (_ 0.0)))
                       values))
            (None)))
       (_ (None))))
    ((None) (None))))

(record Settings
  ((samples I64)))
(define first-settings (→ Settings) (new Settings (samples 1)))
(define (adjusted (input Input)) (→ (Option Settings))
  (match input
    ((Key-Down 49 _) (Some (new Settings (samples 1))))
    ((Key-Down 52 _) (Some (new Settings (samples 4))))
    (_ (None))))
(define (described (settings Settings)) (→ String)
  (string-append (show (● settings samples)) "× MSAA"))
(define (saved (settings Settings)) (→ Bytes)
  (list->array (list (i32->u8 (i64->i32 (● settings samples))))))
(define (restored (bytes Bytes)) (→ Settings)
  ;; The old two-byte save held a path count and resolution scale.
  (unless (or (= (array-length bytes) 1) (= (array-length bytes) 2))
    (panic "the viewer's save holds no settings"))
  (new Settings (samples (if (= (u8->i32 (array-ref bytes 0)) 4) 4 1))))

;; ---- The view ----

;; A sky and the key light it is lit by, named "sun".
(record Lighting
  ((sky (api:Handle api:Sky))
   (key api:Shining)))
;; The scene shown, the light it is shown in, which the viewer disposes of
;; when a view no longer shows them, the shadow cascade inspected, or -1,
;; and how many views came before, which names the next view's resources.
(record View
  ((mesh (api:Handle api:Mesh-Resource))
   (lighting Lighting)
   (cascade I32)
   (count I64)))

;; The page's events, each answered with the next view. The view, the
;; fly, the settings and the frame count are what change from one event
;; to the next; what the loop reaches the page through, and how it saves
;; the settings, it is handed once.
(define (view-loop (gpu Gpu) (r api:Renderer)
                   (dom Dom)
                   (picker File-Picker)
                   (events Events)
                   (fetch Fetch)
                   (out Output-Port)
                   (save (Fn Settings → Unit))
                   (view (Option View))
                   (fly Fly)
                   (settings Settings))
  (→ Unit)
  (let loop ((view view) (fly fly) (settings settings) (timing (new Pair (first 0) (second 0))))
    (match (next-event events)
      ((Frame-Event elapsed)
       (match view
         ((Some shown)
          ;; The last frame's work finishes before this one's is queued, so
          ;; at most one frame waits on the device, and the device starts this
          ;; frame as soon as the last is done rather than at the next display
          ;; refresh after it.
          ((● gpu work-done))
          (let* ((fly (flown fly elapsed))
                 (_ (drawn gpu r shown fly settings)))
            ((● events report-ready))
            (loop (Some shown) fly settings (timed out timing elapsed))))
         ((None)
          ((● events report-ready))
          (loop view fly settings timing))))
      ((Input-Event (Key-Down 111 shift))
       ((● picker open-picker) (if shift (Folder) (Some-Files)))
       (loop view fly settings timing))
      ((Input-Event (Key-Down 118 _))
       (match view ((Some current)
                    (let ((next (- (remainder (+ (● current cascade) 2) 4) 1)))
                      (set! (● current cascade) next)
                      (say dom
                           out
                           (if (< next 0)
                               (described settings)
                               (string-append "Shadow cascade " (show (+ next 1)) " / 3")))))
              (_ (unit)))
       (loop view fly settings timing))
      ((Input-Event input)
       (match (adjusted input)
         ((Some changed)
          (say dom out (described changed))
          (loop view fly changed timing))
         ((None) (loop view (steered fly input) settings timing))))
      ((Files-Event _)
       (match (opened r
                      dom
                      fetch
                      out
                      settings
                      view
                      fly
                      ((● picker chosen-files))
                      (None))
         ((Pair view fly) (loop view fly settings timing))))
      ((Hidden) (save settings) (loop view fly settings timing))
      ((Save-Requested) (save settings) (loop view fly settings timing))
      (_ (loop view fly settings timing)))))

(define (drawn (gpu Gpu)
               (r api:Renderer)
               (view View)
               (fly Fly)
               (settings Settings))
  (→ Unit)
  (let* ((surface ((● gpu current-texture))) (w (● surface width)) (h (● surface height))
         (frame (api:renderer-frame (fly-camera fly (/ (i32->f64 w) (i32->f64 h))) w h
                                    (i64->i32 (● settings samples))
                                    (fly-exposure fly)
                                    (Filmic)
                                    (api:handle-name (● view lighting sky))
                                    (list (new api:Draw (mesh (api:handle-name (● view mesh)))
                                               (bones (list identity-bone))
                                               (frames (list 0)))))))
    (api:present-render! r
                         (api:Renderer-Frame-cascade-set
                          (api:Renderer-Frame-shining-set frame (list (● view lighting key)))
                          (● view cascade))
                         surface)))

(define (timed (out Output-Port) (timing (Pair I32 I32)) (elapsed I32)) (→ (Pair I32 I32))
  (let ((frames (+ 1 (● timing first))) (total (+ elapsed (● timing second))))
    (if (< total 2000)
        (new Pair (first frames) (second total))
        (begin
          (write-line out (string-append "frames: " (show frames) " in " (show total) " ms"))
          (new Pair (first 0) (second 0))))))

;; ---- The files chosen ----

;; The view of the files chosen, the fly looking at a new scene from
;; `eye` or else from outside; or the view as it was, and why, when they
;; cannot be shown. The loop waits here, so one choice is read at a time,
;; and one that arrives meanwhile is read next. Shown, the page says the
;; settings unless they are the first ones, which a visit may have saved.
(define (opened (r api:Renderer)
                (dom Dom)
                (fetch Fetch)
                (out Output-Port)
                (settings Settings)
                (view (Option View))
                (fly Fly)
                (files (List Chosen))
                (eye (Option (List F64))))
  (→ (Pair (Option View) Fly))
  ((● dom set-text) ((● dom document-root)) "Loading…")
  (match (attempt-reading (lambda () (chosen r fetch out view files)))
    ((Ok replacing)
     ((● dom set-text) ((● dom document-root))
      (if (string=? (described settings) (described first-settings))
          ""
          (described settings)))
     (let ((next (replaced r view (● replacing first) (● replacing second))))
       (new Pair
         (first (Some next))
         (second (match (● replacing first)
                   ((Some mesh) (let* ((bounds (api:mesh-bounds mesh))
                                       (over
                                        (Fly-stops-set (fly-over (● bounds first) (● bounds second))
                                                       (● fly stops))))
                                  (match eye ((Some pos) (fly-at over pos)) (_ over))))
                   ((None) fly))))))
    ((Err why)
     (say dom out why)
     (new Pair (first view) (second fly)))))

;; The view of the files chosen: the mesh among them, or the view's; in
;; the light among them, or the view's, or daylight for the first view.
;; What the old view showed that the new one does not is disposed of.
(define (replaced (r api:Renderer)
                  (view (Option View))
                  (mesh (Option (api:Handle api:Mesh-Resource)))
                  (lighting (Option Lighting)))
  (→ View)
  (match view
    ((Some old)
     (match mesh ((Some _) (api:dispose! r (● old mesh))) ((None) (unit)))
     (match lighting ((Some _) (api:dispose! r (● old lighting sky))) ((None) (unit)))
     (new View
       (mesh (match mesh ((Some h) h) ((None) (● old mesh))))
       (lighting (match lighting ((Some l) l) ((None) (● old lighting))))
       (cascade (match mesh ((Some _) -1) ((None) (● old cascade))))
       (count (+ 1 (● old count)))))
    ((None)
     (match mesh
       ((Some h)
        (new View (mesh h) (lighting (match lighting ((Some l) l) ((None) (daylit r)))) (cascade -1)
             (count 1)))
       ((None) (panic "a light with no view to light"))))))

;; The high sun's sky and key light.
(define (daylit (r api:Renderer)) (→ Lighting)
  (let ((d (daylight 1)))
    (new Lighting
      (sky (api:create-sky! r "sky" (daylight-bytes 1)))
      (key (new api:Shining (light "sun") (direction (● d direction)) (irradiance (● d color))
                (disc (● d disc)))))))
;; What the next view's resources are named, apart from the view's own,
;; which are still drawn until they are replaced.
(define (fresh (view (Option View)) (what String)) (→ String)
  (match view ((Some v) (string-append what " " (show (+ 1 (● v count))))) ((None) what)))

;; What the page says under the view, and the console with it.
(define (say (dom Dom) (out Output-Port) (message String)) (→ Unit)
  ((● dom set-text) ((● dom document-root)) message)
  (write-line out message))

;; What the files replace: the scene, by the model among them, and the
;; light, by the HDR file among them. Files with neither refuse, as does
;; a light with no view to light. The light's file is read before the
;; scene is loaded, and nothing after the scene refuses, so files refused
;; leave nothing on the device.
(define (chosen (r api:Renderer)
                (fetch Fetch)
                (out Output-Port)
                (view (Option View))
                (files (List Chosen)))
  (→ (Pair (Option (api:Handle api:Mesh-Resource)) (Option Lighting)))
  (let ((model (outermost (ending files (list ".glb" ".gltf"))))
        (light (outermost (ending files (list ".hdr")))))
    (when (and (none? model) (or (none? light) (none? view)))
      (unreadable (string-append "nothing to show among " (show (length files)) " files")))
    (let* ((hdr (within light
                        (lambda (path)
                          (radiance path (list-ref (read fetch files path (list path)) 0)))))
           (scene (within model
                          (lambda (path)
                            (loaded-scene r (fresh view "scene") out (lambda ((paths (List String)))
                                                                       (→ (List Bytes))
                                                                       (read fetch
                                                                             files
                                                                             path
                                                                             paths))
                                          path)))))
      (new Pair
        (first scene)
        (second (within hdr (lambda (hdr) (hdr-light r (fresh view "sky") hdr))))))))

;; The bytes of the paths that the file at `top` names, fetched together.
(define (read (fetch Fetch) (files (List Chosen)) (top String) (paths (List String)))
  (→ (List Bytes))
  (fetched fetch (map (lambda (path) (address-of files top path)) paths)))

;; Where a path that the file at `top` names is fetched from: a file
;; chosen, at its address; or, when `top` is a link, the path itself,
;; since a scene at an address names its files relative to it. A scene
;; among the user's files reads nothing they did not choose.
(define (address-of (files (List Chosen)) (top String) (path String)) (→ String)
  (match (find (lambda (file) (string=? (● file path) path)) files)
    ((Some file) (● file address))
    ((None)
     (if (any? (lambda (file) (and (string=? (● file path) top) (string=? (● file address) top)))
               files)
         path
         (unreadable (string-append path " is not among the files chosen"))))))

;; The bytes at each address, fetched together.
(define (fetched (fetch Fetch) (addresses (List String))) (→ (List Bytes))
  (map (lambda (reply)
         (match reply
           ((Ok bytes) bytes)
           ((Err why) (unreadable why))))
       ((● fetch fetch-all-bytes) addresses)))

(define (none? (option (Option A))) (→ Bool) (∀ (A))
  (match option
    ((Some _) #f)
    ((None) #t)))

;; `f` of what an option holds.
(define (within (option (Option A)) (f (Fn A → B))) (→ (Option B)) (∀ (A B))
  (match option
    ((Some value) (Some (f value)))
    ((None) (None))))

;; An HDR file read, which a file that is not one refuses.
(define (radiance (name String) (bytes Bytes)) (→ Hdr)
  (match (read-hdr bytes)
    ((Ok hdr) hdr)
    ((Err why) (unreadable (string-append name ": " why)))))

;; A panorama's light, which has no key light of its own.
(define (hdr-light (r api:Renderer) (name String) (hdr Hdr)) (→ Lighting)
  (new Lighting
    (sky (api:create-sky! r name (hdr-bytes hdr)))
    (key (new api:Shining (light "sun") (direction (v3 0.0 1.0 0.0)) (irradiance (v3 0.0 0.0 0.0))
              (disc 1.0)))))

;; The paths of the files with one of the suffixes, in any case.
(define (ending (files (List Chosen)) (suffixes (List String))) (→ (List String))
  (filter (lambda (path) (not (null? (filter (lambda (suffix) (suffix? path suffix)) suffixes))))
          (map (lambda (file) (● file path)) files)))

(define (suffix? (text String) (suffix String)) (→ Bool)
  (and (>= (string-length text) (string-length suffix))
       (string=? (list->string (map lowered
                                    (string->list (substring text
                                                             (- (string-length text)
                                                                (string-length suffix))
                                                             (string-length text)))))
                 suffix)))

(define (lowered (char Char)) (→ Char)
  (let ((code (char->integer char)))
    (if (and (>= code 65) (<= code 90)) (integer->char (+ code 32)) char)))

;; The path in the fewest folders, the first of those.
(define (outermost (paths (List String))) (→ (Option String))
  (fold-left (lambda (best path)
               (match best
                 ((Some other) (if (< (depth path) (depth other)) (Some path) best))
                 ((None) (Some path))))
             (None)
             paths))

(define (depth (path String)) (→ I64)
  (length (filter (lambda (char) (char=? char #\/)) (string->list path))))



;; A scene, and a line saying how large it is.
(define (loaded-scene (r api:Renderer) (name String) (out Output-Port)
                      (read (Fn (List String) → (List Bytes))) (path String))
  (→ (api:Handle api:Mesh-Resource))
  (let* ((h (api:create-scene-mesh! r name read (Model-Node path)))
         (n (api:mesh-counts h))
         (bounds (api:mesh-bounds h)))
    (write-line out
                (string-append "scene: "
                               (show (● n first))
                               " vertices, "
                               (show (● n second))
                               " triangles, from "
                               (string-join (map show (● bounds first)) " ")
                               " to "
                               (string-join (map show (● bounds second)) " ")))
    h))

;; ---- The page ----

(define (main (gpu Gpu)
              (dom Dom)
              (fetch Fetch)
              (picker File-Picker)
              (events Events)
              (storage Page-Storage)
              (out Output-Port))
  (→ Unit)
  (run-page events
            storage
            (lambda () first-settings)
            saved
            restored
            (lambda ((settings Settings) (save (Fn Settings → Unit)))
              (→ Unit)
              (viewed gpu dom fetch picker events out settings save))))

;; The page from its query's files, or from nothing, with the settings it
;; saved.
(define (viewed (gpu Gpu)
                (dom Dom)
                (fetch Fetch)
                (picker File-Picker)
                (events Events)
                (out Output-Port)
                (settings Settings)
                (save (Fn Settings → Unit)))
  (→ Unit)
  (let* ((r (api:make-renderer gpu (page-recording fetch picker)))
         (_ (api:create-directional-light! r "sun" (Some 1024)))
         (outside (fly-over (list -1.0 -1.0 -1.0) (list 1.0 1.0 1.0)))
         (address ((● fetch page-address))))
    (match (match (query-files address)
             ((Nil) (new Pair (first (None)) (second outside)))
             (files
              (opened r
                      dom
                      fetch
                      out
                      settings
                      (None)
                      outside
                      files
                      (query-eye address))))
      ((Pair view fly)
       (view-loop gpu r dom picker events fetch out save view fly settings)))))
