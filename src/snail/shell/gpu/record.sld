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
                             (create-buffer
                              (lambda (descriptor)
                                (new Gpu-Buffer
                                  (id (made! recording "buffer" (buffer-fields descriptor))))))
                             (write-buffer
                              (lambda (buffer offset bytes)
                                (note! recording
                                       (list "write-buffer"
                                             (show (● buffer id))
                                             (show offset)
                                             (show (array-length bytes))))))
                             (read-buffer
                              (lambda (buffer offset size)
                                (note! recording
                                       (list "read-buffer"
                                             (show (● buffer id))
                                             (show offset)
                                             (show size)))
                                (make-array (i32->i64 size) (i32->u8 0))))
                             (create-multisample-texture (lambda (samples desc)
                                                           (new Gpu-Texture
                                                             (id (made! recording
                                                                        "texture"
                                                                        (Cons (Word samples)
                                                                              (texture-fields
                                                                               desc)))))))
                             (create-layout (lambda (label groups)
                                              (new Gpu-Pipeline-Layout
                                                (id (made! recording
                                                           "pipeline-layout"
                                                           (layout-binding-fields label groups))))))
                             (create-raster-pipeline (lambda (layout samples desc)
                                                       (new Gpu-Render-Pipeline
                                                         (id (made! recording "render-pipeline"
                                                                    (Cons (Word (● layout id))
                                                                          (Cons (Word samples)
                                                                                (pipeline-fields
                                                                                 desc))))))))
                             (create-texture
                              (lambda (descriptor)
                                (new Gpu-Texture
                                  (id
                                   (made! recording "texture" (texture-fields descriptor))))))
                             (create-view
                              (lambda (texture descriptor)
                                (new Gpu-Texture-View
                                  (id (made! recording
                                             "view"
                                             (Cons (Text (show (● texture id)))
                                                   (view-fields descriptor)))))))
                             (write-texture
                              (lambda (copy bytes-per-row width height bytes)
                                (note! recording
                                       (list "write-texture"
                                             (show (● (● copy texture) id))
                                             (copy-text copy)
                                             (show bytes-per-row)
                                             (show width)
                                             (show height)
                                             (show (array-length bytes))))))
                             (decode-image (lambda (bytes) (decoded! recording bytes)))
                             (create-sampler
                              (lambda (descriptor)
                                (new Gpu-Sampler
                                  (id
                                   (made! recording "sampler" (sampler-fields descriptor))))))
                             (create-shader-module
                              (lambda (descriptor)
                                (new Gpu-Shader-Module
                                  (id (made! recording "shader" (module-fields descriptor))))))
                             (create-render-pipeline
                              (lambda (descriptor)
                                (new Gpu-Render-Pipeline
                                  (id
                                   (made! recording
                                          "render-pipeline"
                                          (pipeline-fields descriptor))))))
                             (create-bind-group
                              (lambda (descriptor)
                                (new Gpu-Bind-Group
                                  (id
                                   (made!
                                    recording
                                    "bind-group"
                                    (bind-group-fields descriptor))))))
                             (create-command-encoder
                              (lambda ()
                                (new Gpu-Command-Encoder
                                  (id (transient! recording "encoder" (Nil))))))
                             (copy-buffer-to-buffer
                              (lambda (encoder source
                                               source-offset
                                               destination
                                               destination-offset
                                               size)
                                (note! recording
                                       (list "copy-buffer-to-buffer"
                                             (show (● encoder id))
                                             (show (● source id))
                                             (show source-offset)
                                             (show (● destination id))
                                             (show destination-offset)
                                             (show size)))))
                             (copy-texture-to-buffer
                              (lambda (encoder copy buffer offset bytes-per-row width height)
                                (note! recording
                                       (list "copy-texture-to-buffer"
                                             (show (● encoder id))
                                             (show (● (● copy texture) id))
                                             (copy-text copy)
                                             (show (● buffer id))
                                             (show offset)
                                             (show bytes-per-row)
                                             (show width)
                                             (show height)))))
                             (copy-texture-to-texture
                              (lambda (encoder source destination width height)
                                (note! recording
                                       (list "copy-texture-to-texture"
                                             (show (● encoder id))
                                             (show (● (● source texture) id))
                                             (copy-text source)
                                             (show (● (● destination texture) id))
                                             (copy-text destination)
                                             (show width)
                                             (show height)))))
                             (begin-render-pass
                              (lambda (encoder descriptor)
                                (let* ((encoder (show (● encoder id)))
                                       (attachments (pass-words descriptor)))
                                  (new Gpu-Render-Pass
                                    (id
                                     (transient!
                                      recording
                                      "pass"
                                      (Cons encoder attachments)))))))
                             (set-pipeline
                              (lambda (pass pipeline)
                                (note! recording
                                       (list "set-pipeline"
                                             (show (● pass id))
                                             (show (● pipeline id))))))
                             (set-bind-group
                              (lambda (pass index group)
                                (note! recording
                                       (list "set-bind-group"
                                             (show (● pass id))
                                             (show index)
                                             (show (● group id))))))
                             (set-vertex-buffer
                              (lambda (pass slot buffer offset)
                                (note! recording
                                       (list "set-vertex-buffer"
                                             (show (● pass id))
                                             (show slot)
                                             (show (● buffer id))
                                             (show offset)))))
                             (set-index-buffer
                              (lambda (pass buffer format offset)
                                (note! recording
                                       (list "set-index-buffer"
                                             (show (● pass id))
                                             (show (● buffer id))
                                             (match format
                                               ((Uint16-Index) "uint16")
                                               ((Uint32-Index) "uint32"))
                                             (show offset)))))
                             (set-scissor-rect
                              (lambda (pass x y width height)
                                (note! recording
                                       (list "set-scissor-rect"
                                             (show (● pass id))
                                             (show x)
                                             (show y)
                                             (show width)
                                             (show height)))))
                             (draw
                              (lambda (pass vertices instances first-vertex first-instance)
                                (note! recording
                                       (list "draw"
                                             (show (● pass id))
                                             (show vertices)
                                             (show instances)
                                             (show first-vertex)
                                             (show first-instance)))))
                             (draw-indexed
                              (lambda (pass indices
                                            instances
                                            first-index
                                            base-vertex
                                            first-instance)
                                (note! recording
                                       (list "draw-indexed"
                                             (show (● pass id))
                                             (show indices)
                                             (show instances)
                                             (show first-index)
                                             (show base-vertex)
                                             (show first-instance)))))
                             (draw-indexed-indirect
                              (lambda (pass buffer offset)
                                (note! recording
                                       (list "draw-indexed-indirect"
                                             (show (● pass id))
                                             (show (● buffer id))
                                             (show offset)))))
                             (end-pass
                              (lambda (pass)
                                (note! recording (list "end-pass" (show (● pass id))))))
                             (create-compute-pipeline
                              (lambda (descriptor)
                                (new Gpu-Compute-Pipeline
                                  (id (made! recording
                                             "compute-pipeline"
                                             (compute-pipeline-fields descriptor))))))
                             (begin-compute-pass
                              (lambda (encoder)
                                (new Gpu-Compute-Pass
                                  (id (transient! recording
                                                  "compute-pass"
                                                  (list (show (● encoder id))))))))
                             (begin-timed-compute-pass
                              (lambda (encoder writes)
                                (new Gpu-Compute-Pass
                                  (id (transient! recording
                                                  "compute-pass"
                                                  (Cons (show (● encoder id))
                                                        (timestamp-words writes)))))))
                             (begin-timed-render-pass
                              (lambda (encoder descriptor writes)
                                (let* ((encoder (show (● encoder id)))
                                       (attachments (pass-words descriptor)))
                                  (new Gpu-Render-Pass
                                    (id (transient! recording
                                                    "pass"
                                                    (Cons encoder
                                                          (append attachments
                                                                  (timestamp-words writes)))))))))
                             (create-query-set
                              (lambda (descriptor)
                                (new Gpu-Query-Set
                                  (id
                                   (made! recording "query-set" (query-set-fields descriptor))))))
                             (resolve-query-set
                              (lambda (encoder query-set first count buffer offset)
                                (note! recording
                                       (list "resolve-query-set"
                                             (show (● encoder id))
                                             (show (● query-set id))
                                             (show first)
                                             (show count)
                                             (show (● buffer id))
                                             (show offset)))))
                             (set-compute-pipeline
                              (lambda (pass pipeline)
                                (note! recording
                                       (list "set-compute-pipeline"
                                             (show (● pass id))
                                             (show (● pipeline id))))))
                             (set-compute-bind-group
                              (lambda (pass index group)
                                (note! recording
                                       (list "set-compute-bind-group"
                                             (show (● pass id))
                                             (show index)
                                             (show (● group id))))))
                             (dispatch-workgroups
                              (lambda (pass x y z)
                                (note! recording
                                       (list "dispatch-workgroups"
                                             (show (● pass id))
                                             (show x)
                                             (show y)
                                             (show z)))))
                             (dispatch-workgroups-indirect
                              (lambda (pass buffer offset)
                                (note! recording
                                       (list "dispatch-workgroups-indirect"
                                             (show (● pass id))
                                             (show (● buffer id))
                                             (show offset)))))
                             (end-compute-pass
                              (lambda (pass)
                                (note! recording (list "end-compute-pass" (show (● pass id))))))
                             (finish
                              (lambda (encoder)
                                (let ((encoder (show (● encoder id))))
                                  (new Gpu-Command-Buffer
                                    (id
                                     (transient! recording "command-buffer" (list encoder)))))))
                             (submit (lambda (buffers) (submitted! recording buffers)))
                             (work-done (lambda () (note! recording (list "work-done"))))
                             (current-texture
                              (lambda ()
                                (new Image
                                  (texture
                                   (new Gpu-Texture (id (transient! recording "canvas" (Nil)))))
                                  (width 640)
                                  (height 480))))
                             (destroy
                              (lambda (object)
                                (note!
                                 recording
                                 (list "destroy" (show (object-id object))))))))))
          (new Pair (first value) (second (reverse (● recording lines)))))))

    ;; ---- Objects ----

    ;; Objects are numbered from 1 in the order they are made.

    (define (numbered! (recording Recording)) (→ I32)
      (let ((id (● recording next)))
        (set! (● recording next) (+ id 1))
        id))

    (define (made! (recording Recording) (kind String) (fields (List Field))) (→ I32)
      (let ((id (numbered! recording)))
        (note! recording (list "create" kind (show id) (fields-text fields)))
        id))

    ;; A frame's object, recorded with what it was made from.

    (define (transient! (recording Recording) (kind String) (words (List String))) (→ I32)
      (let ((id (numbered! recording)))
        (note! recording (append (list kind (show id)) words))
        id))

    (define (object-id (object Gpu-Object)) (→ I32)
      (match object
        ((Pipeline-Layout-Object layout) (● layout id))
        ((Buffer-Object buffer) (● buffer id))
        ((Texture-Object texture) (● texture id))
        ((View-Object view) (● view id))
        ((Sampler-Object sampler) (● sampler id))
        ((Module-Object module) (● module id))
        ((Pipeline-Object pipeline) (● pipeline id))
        ((Compute-Pipeline-Object pipeline) (● pipeline id))
        ((Bind-Group-Object group) (● group id))
        ((Query-Set-Object query-set) (● query-set id))))

    ;; A pass's timestamp writes as the page's call sends them.
    (define (timestamp-words (writes Timestamp-Writes)) (→ (List String))
      (list "timestamps"
            (show (● writes query-set id))
            (show (● writes beginning))
            (show (● writes end))))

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
                  (list (list "depth" (show (● attachment view id)))
                        (match (● attachment load)
                          ((Clear-Depth depth) (list "clear" (show depth)))
                          ((Keep-Depth) (list "load"))
                          ((Read-Only-Depth) (list "read-only")))
                        (list (if (● attachment store) "store" "discard")))))
                ((None) (Nil)))))

    (define (attachment-words (attachment Color-Attachment)) (→ (List String))
      (concatenate (list (list (show (● attachment view id)))
                         (match (● attachment load)
                           ((Clear color)
                            (list "clear"
                                  (show (● color red))
                                  (show (● color green))
                                  (show (● color blue))
                                  (show (● color alpha))))
                           ((Keep) (list "load")))
                         (list (if (● attachment store) "store" "discard")))))

    (define (copy-text (copy Texture-Copy)) (→ String)
      (string-append "mip "
                     (show (● copy mip))
                     " at "
                     (show (● copy x))
                     ","
                     (show (● copy y))
                     " layer "
                     (show (● copy layer))))

    (define (submitted! (recording Recording) (buffers (List Gpu-Command-Buffer))) (→ Unit)
      (note! recording
             (Cons "submit" (map (lambda (buffer) (show (● buffer id))) buffers))))

    ;; ---- Images ----

    ;; A PNG's size is in its header, big-endian after the signature and
    ;; the header's length and type; anything else is one texel.

    (define (decoded! (recording Recording) (bytes Bytes)) (→ (Option Image))
      (let* ((png? (and (>= (array-length bytes) 24) (= (array-ref bytes 1) 80)))
             (width (if png? (big-endian bytes 16) 1))
             (height (if png? (big-endian bytes 20) 1)))
        (Some (new Image
                (texture
                 (new Gpu-Texture
                   (id
                    (transient! recording "decode-image" (list (show width) (show height))))))
                (width width)
                (height height)))))

    (define (big-endian (bytes Bytes) (at I64)) (→ I32)
      (fold-left (lambda (value index)
                   (i32-or (i32-shift-left value 8) (u8->i32 (array-ref bytes (+ at index)))))
                 0
                 (iota 4)))

    ))
