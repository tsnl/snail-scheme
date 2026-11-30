;; A `Gpu` that runs nothing: it numbers the objects a program
;; makes and records a line for each operation the page would send to the
;; host, so a graphics library's test reads what it asked of WebGPU. A
;; buffer reads as zeros, an image is as large as its PNG header says, and
;; the canvas is 640 by 480.
(define-library (snail shell gpu record)
  (export
   with-recorded-gpu)
  (import
   (snail core base)
   (snail shell gpu))
  (begin

    ;; ---- Recording ----

    (record Recording
      ((next I32)
       (lines (List String))))

    (define (note! (recording Recording) (words (List String))) (→ Unit)
      (set! (● recording lines) (Cons (string-join words " ") (● recording lines))))

    ;; The work's answer and the lines it recorded, in order.

    (define (with-recorded-gpu (work (Fn Gpu → T)))
      (→ (Pair T (List String)))
      (∀ (T))
      (let ((recording (new Recording (next 1) (lines (Nil)))))
        (let ((value (work (new Gpu
                             (request-device
                              (lambda ()
                                (note! recording (list "request-device"))
                                (new Device-Info
                                  (format (Bgra8-Unorm))
                                  (features (Nil))
                                  (storage-binding-size 134217728))))
                             (storage-binding-size (lambda () 134217728))
                             (create-buffer
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "buffer" (buffer-fields descriptor)))))
                             (write-buffer
                              (lambda (buffer offset bytes)
                                (note! recording
                                       (list "write-buffer"
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)
                                             (repr (array-length bytes))))))
                             (read-buffer
                              (lambda (buffer offset size)
                                (note! recording
                                       (list "read-buffer"
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)
                                             (repr size)))
                                (make-array (i32->i64 size) (i32->u8 0))))
                             (create-multisample-texture (lambda (samples desc)
                                                           (unsafe-gpu-handle (made! recording
                                                                                     "texture"
                                                                                     (Cons
                                                                                      (Word samples)
                                                                                      (texture-fields
                                                                                       desc))))))
                             (create-layout (lambda (label groups)
                                              (unsafe-gpu-handle (made! recording
                                                                        "pipeline-layout"
                                                                        (layout-binding-fields label
                                                                                               groups)))))
                             (create-raster-pipeline (lambda (layout samples desc)
                                                       (unsafe-gpu-handle
                                                        (made! recording "render-pipeline"
                                                               (Cons (Word (gpu-handle-id layout))
                                                                     (Cons (Word samples)
                                                                           (pipeline-fields
                                                                            desc)))))))
                             (create-texture
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "texture" (texture-fields descriptor)))))
                             (create-view
                              (lambda (texture descriptor)
                                (unsafe-gpu-handle (made! recording
                                                          "view"
                                                          (Cons
                                                           (Text (repr (gpu-handle-id texture)))
                                                           (view-fields descriptor))))))
                             (write-texture
                              (lambda (copy bytes-per-row width height bytes)
                                (note! recording
                                       (list "write-texture"
                                             (repr (gpu-handle-id (● copy texture)))
                                             (copy-text copy)
                                             (repr bytes-per-row)
                                             (repr width)
                                             (repr height)
                                             (repr (array-length bytes))))))
                             (decode-image (lambda (bytes) (decoded! recording bytes)))
                             (create-sampler
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "sampler" (sampler-fields descriptor)))))
                             (create-shader-module
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "shader" (module-fields descriptor)))))
                             (create-render-pipeline
                              (lambda (descriptor)
                                (unsafe-gpu-handle (made! recording
                                                          "render-pipeline"
                                                          (pipeline-fields descriptor)))))
                             (create-bind-group
                              (lambda (descriptor)
                                (unsafe-gpu-handle (made!
                                                    recording
                                                    "bind-group"
                                                    (bind-group-fields descriptor)))))
                             (create-command-encoder
                              (lambda ()
                                (unsafe-gpu-handle (transient! recording "encoder" (Nil)))))
                             (copy-buffer-to-buffer
                              (lambda (encoder source
                                               source-offset
                                               destination
                                               destination-offset
                                               size)
                                (note! recording
                                       (list "copy-buffer-to-buffer"
                                             (repr (gpu-handle-id encoder))
                                             (repr (gpu-handle-id source))
                                             (repr source-offset)
                                             (repr (gpu-handle-id destination))
                                             (repr destination-offset)
                                             (repr size)))))
                             (copy-texture-to-buffer
                              (lambda (encoder copy buffer offset bytes-per-row width height)
                                (note! recording
                                       (list "copy-texture-to-buffer"
                                             (repr (gpu-handle-id encoder))
                                             (repr (gpu-handle-id (● copy texture)))
                                             (copy-text copy)
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)
                                             (repr bytes-per-row)
                                             (repr width)
                                             (repr height)))))
                             (copy-texture-to-texture
                              (lambda (encoder source destination width height)
                                (note! recording
                                       (list "copy-texture-to-texture"
                                             (repr (gpu-handle-id encoder))
                                             (repr (gpu-handle-id (● source texture)))
                                             (copy-text source)
                                             (repr (gpu-handle-id (● destination texture)))
                                             (copy-text destination)
                                             (repr width)
                                             (repr height)))))
                             (begin-render-pass
                              (lambda (encoder descriptor)
                                (let* ((encoder (repr (gpu-handle-id encoder)))
                                       (attachments (pass-words descriptor)))
                                  (unsafe-gpu-handle (transient!
                                                      recording
                                                      "pass"
                                                      (Cons encoder attachments))))))
                             (set-pipeline
                              (lambda (pass pipeline)
                                (note! recording
                                       (list "set-pipeline"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id pipeline))))))
                             (set-bind-group
                              (lambda (pass index group)
                                (note! recording
                                       (list "set-bind-group"
                                             (repr (gpu-handle-id pass))
                                             (repr index)
                                             (repr (gpu-handle-id group))))))
                             (set-vertex-buffer
                              (lambda (pass slot buffer offset)
                                (note! recording
                                       (list "set-vertex-buffer"
                                             (repr (gpu-handle-id pass))
                                             (repr slot)
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)))))
                             (set-index-buffer
                              (lambda (pass buffer format offset)
                                (note! recording
                                       (list "set-index-buffer"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id buffer))
                                             (match format
                                               ((Uint16-Index) "uint16")
                                               ((Uint32-Index) "uint32"))
                                             (repr offset)))))
                             (set-scissor-rect
                              (lambda (pass x y width height)
                                (note! recording
                                       (list "set-scissor-rect"
                                             (repr (gpu-handle-id pass))
                                             (repr x)
                                             (repr y)
                                             (repr width)
                                             (repr height)))))
                             (draw
                              (lambda (pass vertices instances first-vertex first-instance)
                                (note! recording
                                       (list "draw"
                                             (repr (gpu-handle-id pass))
                                             (repr vertices)
                                             (repr instances)
                                             (repr first-vertex)
                                             (repr first-instance)))))
                             (draw-indexed
                              (lambda (pass indices
                                            instances
                                            first-index
                                            base-vertex
                                            first-instance)
                                (note! recording
                                       (list "draw-indexed"
                                             (repr (gpu-handle-id pass))
                                             (repr indices)
                                             (repr instances)
                                             (repr first-index)
                                             (repr base-vertex)
                                             (repr first-instance)))))
                             (draw-indexed-indirect
                              (lambda (pass buffer offset)
                                (note! recording
                                       (list "draw-indexed-indirect"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)))))
                             (end-pass
                              (lambda (pass)
                                (note! recording (list "end-pass" (repr (gpu-handle-id pass))))))
                             (create-compute-pipeline
                              (lambda (descriptor)
                                (unsafe-gpu-handle (made! recording
                                                          "compute-pipeline"
                                                          (compute-pipeline-fields descriptor)))))
                             (begin-compute-pass
                              (lambda (encoder)
                                (unsafe-gpu-handle (transient! recording
                                                               "compute-pass"
                                                               (list
                                                                (repr (gpu-handle-id encoder)))))))
                             (begin-timed-compute-pass
                              (lambda (encoder writes)
                                (unsafe-gpu-handle (transient! recording
                                                               "compute-pass"
                                                               (Cons (repr (gpu-handle-id encoder))
                                                                     (timestamp-words writes))))))
                             (begin-timed-render-pass
                              (lambda (encoder descriptor writes)
                                (let* ((encoder (repr (gpu-handle-id encoder)))
                                       (attachments (pass-words descriptor)))
                                  (unsafe-gpu-handle (transient! recording
                                                                 "pass"
                                                                 (Cons encoder
                                                                       (append attachments
                                                                               (timestamp-words
                                                                                writes))))))))
                             (create-query-set
                              (lambda (descriptor)
                                (unsafe-gpu-handle
                                 (made! recording "query-set" (query-set-fields descriptor)))))
                             (resolve-query-set
                              (lambda (encoder query-set first count buffer offset)
                                (note! recording
                                       (list "resolve-query-set"
                                             (repr (gpu-handle-id encoder))
                                             (repr (gpu-handle-id query-set))
                                             (repr first)
                                             (repr count)
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)))))
                             (set-compute-pipeline
                              (lambda (pass pipeline)
                                (note! recording
                                       (list "set-compute-pipeline"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id pipeline))))))
                             (set-compute-bind-group
                              (lambda (pass index group)
                                (note! recording
                                       (list "set-compute-bind-group"
                                             (repr (gpu-handle-id pass))
                                             (repr index)
                                             (repr (gpu-handle-id group))))))
                             (dispatch-workgroups
                              (lambda (pass x y z)
                                (note! recording
                                       (list "dispatch-workgroups"
                                             (repr (gpu-handle-id pass))
                                             (repr x)
                                             (repr y)
                                             (repr z)))))
                             (dispatch-workgroups-indirect
                              (lambda (pass buffer offset)
                                (note! recording
                                       (list "dispatch-workgroups-indirect"
                                             (repr (gpu-handle-id pass))
                                             (repr (gpu-handle-id buffer))
                                             (repr offset)))))
                             (end-compute-pass
                              (lambda (pass)
                                (note! recording
                                       (list "end-compute-pass" (repr (gpu-handle-id pass))))))
                             (finish
                              (lambda (encoder)
                                (let ((encoder (repr (gpu-handle-id encoder))))
                                  (unsafe-gpu-handle
                                   (transient! recording "command-buffer" (list encoder))))))
                             (submit (lambda (buffers) (submitted! recording buffers)))
                             (work-done (lambda () (note! recording (list "work-done"))))
                             (current-texture
                              (lambda ()
                                (new Image
                                  (texture
                                   (unsafe-gpu-handle (transient! recording "canvas" (Nil))))
                                  (width 640)
                                  (height 480))))
                             (destroy
                              (lambda (object)
                                (note!
                                 recording
                                 (list "destroy" (repr (object-id object))))))))))
          (Pair value (reverse (● recording lines))))))

    ;; ---- Objects ----

    ;; Objects are numbered from 1 in the order they are made.

    (define (numbered! (recording Recording)) (→ I32)
      (let ((id (● recording next)))
        (set! (● recording next) (+ id 1))
        id))

    (define (made! (recording Recording) (kind String) (fields (List Field))) (→ I32)
      (let ((id (numbered! recording)))
        (note! recording (list "create" kind (repr id) (fields-text fields)))
        id))

    ;; A frame's object, recorded with what it was made from.

    (define (transient! (recording Recording) (kind String) (words (List String))) (→ I32)
      (let ((id (numbered! recording)))
        (note! recording (append (list kind (repr id)) words))
        id))

    (define (object-id (object Gpu-Object)) (→ I32)
      (match object
        ((Pipeline-Layout-Object layout) (gpu-handle-id layout))
        ((Buffer-Object buffer) (gpu-handle-id buffer))
        ((Texture-Object texture) (gpu-handle-id texture))
        ((View-Object view) (gpu-handle-id view))
        ((Sampler-Object sampler) (gpu-handle-id sampler))
        ((Module-Object module) (gpu-handle-id module))
        ((Pipeline-Object pipeline) (gpu-handle-id pipeline))
        ((Compute-Pipeline-Object pipeline) (gpu-handle-id pipeline))
        ((Bind-Group-Object group) (gpu-handle-id group))
        ((Query-Set-Object query-set) (gpu-handle-id query-set))))

    ;; A pass's timestamp writes as the page's call sends them.
    (define (timestamp-words (writes Timestamp-Writes)) (→ (List String))
      (list "timestamps"
            (repr (gpu-handle-id (● writes query-set)))
            (repr (● writes beginning))
            (repr (● writes end))))

    ;; A pass's attachments as the page's calls send them: each view, its
    ;; load and its store.

    (define (pass-words (descriptor Render-Pass-Descriptor)) (→ (List String))
      (append (concatenate
               (map (lambda (optional)
                      (match optional
                        ((Some attachment) (attachment-words attachment))
                        ((None) (list "none"))))
                    (● descriptor colors)))
              (match (● descriptor depth)
                ((Some attachment)
                 (concatenate
                  (list (list "depth" (repr (gpu-handle-id (● attachment view))))
                        (match (● attachment load)
                          ((Clear-Depth depth) (list "clear" (repr depth)))
                          ((Keep-Depth) (list "load"))
                          ((Read-Only-Depth) (list "read-only")))
                        (list (if (● attachment store) "store" "discard")))))
                ((None) (Nil)))))

    (define (attachment-words (attachment Color-Attachment)) (→ (List String))
      (concatenate (list (list (repr (gpu-handle-id (● attachment view))))
                         (match (● attachment load)
                           ((Clear color)
                            (list "clear"
                                  (repr (● color red))
                                  (repr (● color green))
                                  (repr (● color blue))
                                  (repr (● color alpha))))
                           ((Keep) (list "load")))
                         (list (if (● attachment store) "store" "discard")))))

    (define (copy-text (copy Texture-Copy)) (→ String)
      (string-append "mip "
                     (repr (● copy mip))
                     " at "
                     (repr (● copy x))
                     ","
                     (repr (● copy y))
                     " layer "
                     (repr (● copy layer))))

    (define (submitted! (recording Recording) (buffers (List Gpu-Command-Buffer))) (→ Unit)
      (note! recording
             (Cons "submit" (map (lambda (buffer) (repr (gpu-handle-id buffer))) buffers))))

    ;; ---- Images ----

    ;; A PNG's size is in its header, big-endian after the signature and
    ;; the header's length and type; anything else is one texel.

    (define (decoded! (recording Recording) (bytes Bytes)) (→ (Option Image))
      (let* ((png? (and (>= (array-length bytes) 24) (= (array-ref bytes 1) 80)))
             (width (if png? (big-endian bytes 16) 1))
             (height (if png? (big-endian bytes 20) 1)))
        (Some (new Image
                (texture
                 (unsafe-gpu-handle
                  (transient! recording "decode-image" (list (repr width) (repr height)))))
                (width width)
                (height height)))))

    (define (big-endian (bytes Bytes) (at I64)) (→ I32)
      (fold-left (lambda (value index)
                   (i32-or (i32-shift-left value 8) (u8->i32 (array-ref bytes (+ at index)))))
                 0
                 (iota 4)))

    ))
