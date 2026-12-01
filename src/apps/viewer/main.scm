;; Fly through a glTF or GLB with the forward renderer. Drop files or URLs,
;; or open a file with O and a folder with Shift+O. An optional Radiance
;; panorama supplies the environment. The same inputs can be specified with
;; ?model=ADDRESS&env=ADDRESS&eye=x,y,z,yaw,pitch.
(import
 (snail core base)
 (only (snail shell dom page) Page-Dom)
 (only (snail shell files page) Page-File-Picker)
 (only (snail shell fetch page) Page-Fetch)
 (snail core io)
 (snail shell json)
 (only (snail shell app)
       next-event
       Frame-Event
       Input-Event
       Files-Event
       Input
       Key-Down
       Hidden
       Save-Requested)
 (only (snail shell page) Host-Events Host-Storage run-page report-ready)
 (only (snail shell fetch) fetch-all-bytes page-address)
 (only (snail shell dom) document-root set-text)
 (snail shell files)
 (only (snail shell gpu) Host-Gpu view-of View-Object Texture-Format current-texture work-done)
 (snail shell graphics pod)
 (snail shell graphics forward)
 (snail shell graphics gltf)
 (prefix (snail shell graphics renderer) api:)
 (snail shell graphics renderer page)
 (only (snail shell game rigid-body) V3 v3)
 (snail shell graphics fly))

(legacy-mutation)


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
    (cond ((string-prefix? key (substring query 0 end))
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
  (string-append (repr (● settings samples)) "× MSAA"))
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
(define (view-loop (gpu Host-Gpu) (r (api:Renderer Host-Gpu))
                   (dom Page-Dom)
                   (picker Page-File-Picker)
                   (events Host-Events)
                   (fetch Page-Fetch)
                   (out Standard-Output)
                   (save (Fn Settings → Unit ! IO Suspend))
                   (view (Option View))
                   (fly Fly)
                   (settings Settings))
  (→ Unit) (! IO Suspend)
  (let loop ((view view) (fly fly) (settings settings) (timing (Pair 0 0)))
    (match (next-event events)
      ((Frame-Event elapsed)
       (match view
         ((Some shown)
          ;; The last frame's work finishes before this one's is queued, so
          ;; at most one frame waits on the device, and the device starts this
          ;; frame as soon as the last is done rather than at the next display
          ;; refresh after it.
          (work-done gpu)
          (let* ((fly (flown fly elapsed))
                 (_ (drawn gpu r shown fly settings)))
            (report-ready events)
            (loop (Some shown) fly settings (timed out timing elapsed))))
         ((None)
          (report-ready events)
          (loop view fly settings timing))))
      ((Input-Event (Key-Down 111 shift))
       (open-picker picker (if shift (Folder) (Some-Files)))
       (loop view fly settings timing))
      ((Input-Event (Key-Down 118 _))
       (match view
         ((Some current)
          (let ((next (- (remainder (+ (● current cascade) 2) 4) 1)))
            (say dom out (if (< next 0) (described settings)
                             (string-append "Shadow cascade " (repr (+ next 1)) " / 3")))
            (loop (Some (View-cascade-set current next)) fly settings timing)))
         ((None) (loop view fly settings timing))))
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
                      (chosen-files picker)
                      (None))
         ((Pair view fly) (loop view fly settings timing))))
      ((Hidden) (save settings) (loop view fly settings timing))
      ((Save-Requested) (save settings) (loop view fly settings timing))
      (_ (loop view fly settings timing)))))

(define (drawn (gpu Host-Gpu)
               (r (api:Renderer Host-Gpu))
               (view View)
               (fly Fly)
               (settings Settings))
  (→ Unit) (! IO Suspend)
  (let* ((surface (current-texture gpu)) (w (● surface width)) (h (● surface height))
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

(define (timed (out Standard-Output) (timing (Pair I32 I32)) (elapsed I32))
  (→ (Pair I32 I32))
  (! IO Suspend)
  (let ((frames (+ 1 (● timing first))) (total (+ elapsed (● timing second))))
    (if (< total 2000)
        (Pair frames total)
        (begin
          (ok-or-panic
           (write-line out (string-append "frames: " (repr frames) " in " (repr total) " ms")))
          (Pair 0 0)))))

;; ---- The files chosen ----

;; The view of the files chosen, the fly looking at a new scene from
;; `eye` or else from outside; or the view as it was, and why, when they
;; cannot be shown. The loop waits here, so one choice is read at a time,
;; and one that arrives meanwhile is read next. Shown, the page says the
;; settings unless they are the first ones, which a visit may have saved.
(define (opened (r (api:Renderer Host-Gpu))
                (dom Page-Dom)
                (fetch Page-Fetch)
                (out Standard-Output)
                (settings Settings)
                (view (Option View))
                (fly Fly)
                (files (List Chosen))
                (eye (Option (List F64))))
  (→ (Pair (Option View) Fly)) (! IO Suspend)
  (set-text dom (document-root dom) "Loading…")
  (match (attempt-reading (lambda () (chosen r fetch out view files)))
    ((Ok replacing)
     (set-text dom (document-root dom)
               (if (= (described settings) (described first-settings))
                   ""
                   (described settings)))
     (let ((next (replaced r view (● replacing first) (● replacing second))))
       (Pair (Some next) (match (● replacing first)
                           ((Some mesh) (let* ((bounds (api:mesh-bounds mesh))
                                               (over
                                                (Fly-stops-set
                                                 (fly-over (● bounds first) (● bounds second))
                                                 (● fly stops))))
                                          (match eye ((Some pos) (fly-at over pos)) (_ over))))
                           ((None) fly)))))
    ((Err why)
     (say dom out why)
     (Pair view fly))))

;; The view of the files chosen: the mesh among them, or the view's; in
;; the light among them, or the view's, or daylight for the first view.
;; What the old view showed that the new one does not is disposed of.
(define (replaced (r (api:Renderer Host-Gpu))
                  (view (Option View))
                  (mesh (Option (api:Handle api:Mesh-Resource)))
                  (lighting (Option Lighting)))
  (→ View) (! IO Suspend)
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
(define (daylit (r (api:Renderer Host-Gpu))) (→ Lighting) (! IO Suspend)
  (let ((d (daylight 1)))
    (new Lighting
      (sky (api:create-sky! r "sky" (daylight-bytes 1)))
      (key (new api:Shining (light "sun") (direction (● d direction)) (irradiance (● d color))
                (disc (● d disc)))))))
;; What the next view's resources are named, apart from the view's own,
;; which are still drawn until they are replaced.
(define (fresh (view (Option View)) (what String)) (→ String)
  (match view ((Some v) (string-append what " " (repr (+ 1 (● v count))))) ((None) what)))

;; What the page says under the view, and the console with it.
(define (say (dom Page-Dom) (out Standard-Output) (message String)) (→ Unit) (! IO Suspend)
  (set-text dom (document-root dom) message)
  (ok-or-panic (write-line out message)))

;; What the files replace: the scene, by the model among them, and the
;; light, by the HDR file among them. Files with neither refuse, as does
;; a light with no view to light. The light's file is read before the
;; scene is loaded, and nothing after the scene refuses, so files refused
;; leave nothing on the device.
(define (chosen (r (api:Renderer Host-Gpu))
                (fetch Page-Fetch)
                (out Standard-Output)
                (view (Option View))
                (files (List Chosen)))
  (→ (Pair (Option (api:Handle api:Mesh-Resource)) (Option Lighting))) (! IO Suspend Invalid-Gltf)
  (let ((model (outermost (ending files (list ".glb" ".gltf"))))
        (light (outermost (ending files (list ".hdr")))))
    (when (and (none? model) (or (none? light) (none? view)))
      (unreadable (string-append "nothing to show among " (repr (length files)) " files")))
    (let* ((hdr (within light
                        (lambda (path)
                          (radiance path (list-ref (read fetch files path (list path)) 0)))))
           (scene (within model
                          (lambda (path)
                            (loaded-scene r (fresh view "scene") out (lambda ((paths (List String)))
                                                                       (→ (List Bytes))
                                                                       (! IO Suspend Invalid-Gltf)
                                                                       (read fetch
                                                                             files
                                                                             path
                                                                             paths))
                                          path)))))
      (Pair scene (within hdr (lambda (hdr) (hdr-light r (fresh view "sky") hdr)))))))

;; The bytes of the paths that the file at `top` names, fetched together.
(define (read (fetch Page-Fetch) (files (List Chosen)) (top String) (paths (List String)))
  (→ (List Bytes)) (! IO Suspend Invalid-Gltf)
  (fetched fetch (map (lambda (path) (address-of files top path)) paths)))

;; Where a path that the file at `top` names is fetched from: a file
;; chosen, at its address; or, when `top` is a link, the path itself,
;; since a scene at an address names its files relative to it. A scene
;; among the user's files reads nothing they did not choose.
(define (address-of (files (List Chosen)) (top String) (path String))
  (→ String)
  (! Suspend Invalid-Gltf)
  (match (find (lambda (file) (= (● file path) path)) files)
    ((Some file) (● file address))
    ((None)
     (if (any? (lambda (file) (and (= (● file path) top) (= (● file address) top)))
               files)
         path
         (unreadable (string-append path " is not among the files chosen"))))))

;; The bytes at each address, fetched together.
(define (fetched (fetch Page-Fetch) (addresses (List String)))
  (→ (List Bytes))
  (! IO Suspend Invalid-Gltf)
  (map (lambda (reply)
         (match reply
           ((Ok bytes) bytes)
           ((Err why) (unreadable why))))
       (fetch-all-bytes fetch addresses)))

(define (none? (option (Option A))) (→ Bool) (∀ (A))
  (match option
    ((Some _) #f)
    ((None) #t)))

;; `f` of what an option holds.
(define (within (option (Option A)) (f (Fn A → B ! E)))
  (→ (Option B))
  (! E)
  (∀ (A B E))
  (match option
    ((Some value) (Some (f value)))
    ((None) (None))))

;; An HDR file read, which a file that is not one refuses.
(define (radiance (name String) (bytes Bytes)) (→ Hdr) (! Suspend Invalid-Gltf)
  (match (read-hdr bytes)
    ((Ok hdr) hdr)
    ((Err why) (unreadable (string-append name ": " why)))))

;; A panorama's light, which has no key light of its own.
(define (hdr-light (r (api:Renderer Host-Gpu)) (name String) (hdr Hdr)) (→ Lighting) (! IO Suspend)
  (new Lighting
    (sky (api:create-sky! r name (hdr-bytes hdr)))
    (key (new api:Shining (light "sun") (direction (v3 0.0 1.0 0.0)) (irradiance (v3 0.0 0.0 0.0))
              (disc 1.0)))))

;; The paths of the files with one of the suffixes, in any case.
(define (ending (files (List Chosen)) (suffixes (List String))) (→ (List String))
  (filter (lambda (path) (not (null? (filter (lambda (suffix) (suffix? path suffix)) suffixes))))
          (map (lambda (file) (● file path)) files)))

(define (suffix? (text String) (suffix String)) (→ Bool)
  (string-suffix? suffix (list->string (map lowered (string->list text)))))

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
  (length (filter (lambda (char) (= char #\/)) (string->list path))))



;; A scene, and a line saying how large it is.
(define (loaded-scene (r (api:Renderer Host-Gpu)) (name String) (out Standard-Output)
                      (read (Fn (List String) → (List Bytes) ! IO Suspend Invalid-Gltf))
                      (path String))
  (→ (api:Handle api:Mesh-Resource)) (! IO Suspend Invalid-Gltf)
  (let* ((h (api:create-scene-mesh! r name read (Model-Node path)))
         (n (api:mesh-counts h))
         (bounds (api:mesh-bounds h)))
    (ok-or-panic (write-line out
                             (string-append "scene: "
                                            (repr (● n first))
                                            " vertices, "
                                            (repr (● n second))
                                            " triangles, from "
                                            (string-join (map repr (● bounds first)) " ")
                                            " to "
                                            (string-join (map repr (● bounds second)) " "))))
    h))

;; ---- The page ----

(define (main (gpu Host-Gpu)
              (dom Page-Dom)
              (fetch Page-Fetch)
              (picker Page-File-Picker)
              (events Host-Events)
              (storage Host-Storage)
              (out Standard-Output))
  (→ Unit) (! IO Suspend)
  (run-page events
            storage
            (lambda () first-settings)
            saved
            restored
            (lambda ((settings Settings) (save (Fn Settings → Unit ! IO Suspend)))
              (→ Unit) (! IO Suspend)
              (viewed gpu dom fetch picker events out settings save))))

;; The page from its query's files, or from nothing, with the settings it
;; saved.
(define (viewed (gpu Host-Gpu)
                (dom Page-Dom)
                (fetch Page-Fetch)
                (picker Page-File-Picker)
                (events Host-Events)
                (out Standard-Output)
                (settings Settings)
                (save (Fn Settings → Unit ! IO Suspend)))
  (→ Unit) (! IO Suspend)
  (let* ((r (api:make-renderer gpu (page-recording fetch picker)))
         (_ (api:create-directional-light! r "sun" (Some 1024)))
         (outside (fly-over (list -1.0 -1.0 -1.0) (list 1.0 1.0 1.0)))
         (address (page-address fetch)))
    (match (match (query-files address)
             ((Nil) (Pair (None) outside))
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
