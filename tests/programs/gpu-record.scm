;; What the recorded `Gpu` notes of a frame: each object numbered as it
;; is made, with its descriptor's fields; the commands that use them; and
;; an object let go. Then a compute pass's dispatch, and a timed pass whose
;; times are read back: the recording reads zeros, none elapsed.
(import
 (snail core base)
 (snail core io)
 (snail shell gpu))

(legacy-mutation)

(define shader (→ String) "@vertex fn v() -> @builtin(position) vec4f { return vec4f(); }")

(define counting (→ String) "@compute @workgroup_size(64) fn c() {}")

(define (frame (gpu Recorded-Gpu)) (→ Unit) (! IO Suspend)
  (request-device gpu)
  (let* ((buffer (create-buffer gpu
                                (new Buffer-Descriptor
                                  (label "vertices")
                                  (size 64)
                                  (usage (list (Vertex) (Copy-Dst))))))
         (module
          (create-shader-module gpu
                                (new Shader-Module-Descriptor (label "shader") (code shader))))
         (pipeline (create-render-pipeline gpu
                                           (new Render-Pipeline-Descriptor
                                             (label "pipeline")
                                             (module module)
                                             (vertex-entry "v")
                                             (buffers (Nil))
                                             (fragment (Some (new Fragment-State
                                                               (entry "f")
                                                               (targets
                                                                (list (Some (new Color-Target
                                                                              (format
                                                                               (Bgra8-Unorm))
                                                                              (blend
                                                                               (Some
                                                                                over)))))))))
                                             (topology (Triangle-List))
                                             (cull (Cull-None))
                                             (depth (None)))))
         (group (create-bind-group gpu
                                   (new Bind-Group-Descriptor
                                     (label "group")
                                     (pipeline (Render-Pipeline pipeline))
                                     (group 0)
                                     (entries (list (Buffer-Entry 0 buffer 0 0))))))
         (encoder (create-command-encoder gpu))
         (pass (begin-render-pass gpu encoder
                                  (new Render-Pass-Descriptor
                                    (colors (list (Some (new Color-Attachment (resolve (None))
                                                             (view
                                                              (view-of gpu
                                                                       (● (current-texture gpu)
                                                                          texture)
                                                                       1))
                                                             (load (Clear (new Color
                                                                            (red 0.0)
                                                                            (green 0.5)
                                                                            (blue 1.0)
                                                                            (alpha 1.0))))
                                                             (store #t)))))
                                    (depth (None))))))
    (write-buffer gpu buffer 0 (make-array 64 (i32->u8 0)))
    (set-pipeline gpu pass pipeline)
    (set-bind-group gpu pass 0 group)
    (draw gpu pass 3 1 0 0)
    (end-pass gpu pass)
    (submit gpu (list (finish gpu encoder)))
    (destroy gpu (Buffer-Object buffer))))

(define (compute (gpu Recorded-Gpu)) (→ Unit) (! IO)
  (let* ((module
          (create-shader-module gpu
                                (new Shader-Module-Descriptor (label "count") (code counting))))
         (pipeline (create-compute-pipeline gpu
                                            (new Compute-Pipeline-Descriptor
                                              (label "count")
                                              (module module)
                                              (entry "c"))))
         (counts (create-buffer gpu
                                (new Buffer-Descriptor
                                  (label "counts")
                                  (size 256)
                                  (usage (list (Storage))))))
         (group (create-bind-group gpu (new Bind-Group-Descriptor
                                         (label "counts")
                                         (pipeline (Compute-Pipeline pipeline))
                                         (group 0)
                                         (entries (list (Buffer-Entry 0 counts 0 0))))))
         (encoder (create-command-encoder gpu))
         (pass (begin-compute-pass gpu encoder)))
    (set-compute-pipeline gpu pass pipeline)
    (set-compute-bind-group gpu pass 0 group)
    (dispatch-workgroups gpu pass 4 1 1)
    (end-compute-pass gpu pass)
    (submit gpu (list (finish gpu encoder)))))

(define (timed (gpu Recorded-Gpu)) (→ F64) (! IO Suspend)
  (let* ((queries (create-query-set gpu (new Query-Set-Descriptor (label "times") (count 2))))
         (encoder (create-command-encoder gpu))
         (pass (begin-timed-compute-pass gpu encoder
                                         (new Timestamp-Writes
                                           (query-set queries)
                                           (beginning 0)
                                           (end 1)))))
    (end-compute-pass gpu pass)
    (elapsed-seconds (submit-timed gpu encoder queries 2) 0 1)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (result-for-each (lambda (text)
                                      (write-line out text))
                                    (● (with-recorded-gpu (lambda (gpu) (frame gpu))) second)))
                (_ (write-line out "compute:"))
                (_ (result-for-each (lambda (text)
                                      (write-line out text))
                                    (● (with-recorded-gpu (lambda (gpu) (compute gpu))) second)))
                (_ (let ((recorded (with-recorded-gpu timed)))
                     (result-let* ((_ (write-line out "timed:"))
                                   (_ (result-for-each (lambda (text)
                                                         (write-line out text))
                                                       (● recorded second))))
                       (write-line out
                                   (string-append "elapsed: " (f64->string (● recorded first))))))))
    (Ok (unit))))
