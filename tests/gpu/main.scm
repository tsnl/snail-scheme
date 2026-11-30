;; WebGPU through the `gpu` effect on a real device: a frame clears a 4x4
;; texture and the canvas and fills both with a uniform's red, from a
;; record deriving Pod and a shader printed from src/gpu-test/paint.wgsl.scm,
;; copies the
;; texture into a buffer that is read back, and decodes a two-texel PNG,
;; read back the same way. A second frame draws again with the objects the
;; first made.
;; Then an atlas's picture is read back as a PNG, and the checks that need
;; only a device run, including the tensor and splat readbacks. The page
;; reads its own index.html as bytes, and a file it lacks fails; the last
;; frame's work is waited for. tests/browser/gpu.mjs checks what it prints.
(import
 (snail core base)
 (only (snail shell fetch page) Page-Fetch)
 (snail core io)
 (snail shell resource)
 (snail core task)
 (snail shell page)
 (snail shell gpu)
 (snail shell graphics pod)
 (snail shell graphics atlas)
 (only (snail shell fetch) fetch-bytes)
 (gpu-test shaders)
 (gpu-test device)
 (gpu-test tensor)
 (gpu-test splat-train))

(legacy-mutation)

(record Paint-Uniform
  ((color Vec4f))
  (deriving Pod))

(define paint-shape (→ (Shape Paint-Uniform)) (shape))

(define shader (→ String) (string-append (declarations paint-shape) paint))

(define (pipeline-for (gpu Host-Gpu) (module Gpu-Shader-Module) (format Texture-Format))
  (→ Gpu-Render-Pipeline) (! IO)
  (create-render-pipeline gpu
                          (new Render-Pipeline-Descriptor
                            (label "test")
                            (module module)
                            (vertex-entry "vertex_main")
                            (buffers (Nil))
                            (fragment (Some (new Fragment-State
                                              (entry "fragment_main")
                                              (targets (list (Some (new Color-Target
                                                                     (format format)
                                                                     (blend (None)))))))))
                            (topology (Triangle-List))
                            (cull (Cull-None))
                            (depth (None)))))

(define (group-for (gpu Host-Gpu) (pipeline Gpu-Render-Pipeline) (color Gpu-Buffer))
  (→ Gpu-Bind-Group) (! IO)
  (create-bind-group gpu (new Bind-Group-Descriptor
                           (label "test")
                           (pipeline (Render-Pipeline pipeline))
                           (group 0)
                           (entries (list (Buffer-Entry 0 color 0 0))))))

(define (fill (gpu Host-Gpu) (encoder Gpu-Command-Encoder)
              (view Gpu-Texture-View)
              (pipeline Gpu-Render-Pipeline)
              (group Gpu-Bind-Group))
  (→ Unit) (! IO)
  (let ((pass (begin-render-pass gpu encoder
                                 (new Render-Pass-Descriptor
                                   (colors (list (Some (new Color-Attachment (resolve (None))
                                                            (view view)
                                                            (load (Clear (new Color
                                                                           (red 0.0)
                                                                           (green 0.0)
                                                                           (blue 1.0)
                                                                           (alpha 1.0))))
                                                            (store #t)))))
                                   (depth (None))))))
    (set-pipeline gpu pass pipeline)
    (set-bind-group gpu pass 0 group)
    (draw gpu pass 3 1 0 0)
    (end-pass gpu pass)))

;; What the first frame makes and the second uses again: the texture, the
;; image, the paint's uniform, a buffer to read back into, and a pipeline
;; and group for the texture and for the canvas.
(record Painting
  ((target Gpu-Texture)
   (target-view Gpu-Texture-View)
   (image Image)
   (readback Gpu-Buffer)
   (offscreen Gpu-Render-Pipeline)
   (offscreen-group Gpu-Bind-Group)
   (onscreen Gpu-Render-Pipeline)
   (onscreen-group Gpu-Bind-Group)))

(define (painting (gpu Host-Gpu) (info Device-Info)) (→ Painting) (! IO Suspend)
  (let* ((module
          (create-shader-module gpu
                                (new Shader-Module-Descriptor (label "test") (code shader))))
         (target (texture-named gpu "target" 4 4))
         (color (buffer-named gpu "paint" 16 (list (Uniform) (Copy-Dst))))
         (offscreen (pipeline-for gpu module (Rgba8-Unorm)))
         (onscreen (pipeline-for gpu module (● info format))))
    (write-buffer gpu color
                  0
                  (pod-bytes paint-shape
                             (new Paint-Uniform
                               (color (new Vec4f (x 1.0) (y 0.0) (z 0.0) (w 1.0))))))
    (new Painting
      (target target)
      (target-view (view-of gpu target 1))
      (image (match (decode-image gpu two-texels)
               ((Some image) image)
               ((None) (panic "the two texels did not decode"))))
      (readback (buffer-named gpu "readback" 1280 (list (Map-Read) (Copy-Dst))))
      (offscreen offscreen)
      (offscreen-group (group-for gpu offscreen color))
      (onscreen onscreen)
      (onscreen-group (group-for gpu onscreen color)))))

;; The texels of the texture's first row and the image's, each row copied
;; at 256 bytes, the alignment a copy into a buffer needs.

(define (frame (gpu Host-Gpu) (p Painting)) (→ (Pair Bytes Bytes)) (! IO Suspend)
  (let ((encoder (create-command-encoder gpu)) (readback (● p readback)))
    (fill gpu encoder (● p target-view) (● p offscreen) (● p offscreen-group))
    (fill gpu
          encoder
          (view-of gpu (● (current-texture gpu) texture) 1)
          (● p onscreen)
          (● p onscreen-group))
    (copy-texture-to-buffer gpu encoder (whole-texture (● p target)) readback 0 256 4 4)
    (copy-texture-to-buffer gpu
                            encoder
                            (whole-texture (● p image texture))
                            readback
                            1024
                            256
                            2
                            1)
    (submit gpu (list (finish gpu encoder)))
    (Pair (read-buffer gpu readback 0 16) (read-buffer gpu readback 1024 8))))

;; The two texels composed into an atlas with red swapped for blue: blue
;; on the left, green on the right.

(define two-texel-picture
  (→ Picture)
  (new Picture
    (key 1)
    (version 1)
    (width 2)
    (height 1)
    (layers (lambda ()
              (list (new Layer
                      (source (new Source (key 1) (bytes (lambda () two-texels))))
                      (from (new Rect (x 0) (y 0) (width 2) (height 1)))
                      (x 0)
                      (y 0)
                      (swaps (list (Pair 16711680 255)))))))))

;; The picture as a PNG data URL, read back from the atlas.
(define (picture-url (gpu Host-Gpu)) (→ String) (! IO Suspend)
  (let* ((encoder (create-command-encoder gpu))
         (atlas (atlas-pictures gpu (make-atlas gpu "test" 16 1) encoder (list two-texel-picture))))
    (submit gpu (list (finish gpu encoder)))
    (atlas-url gpu atlas 1 (new Rect (x 0) (y 0) (width 2) (height 1)))))

;; ---- Files and waits ----

;; The page's first bytes, and why a missing file has none.

(define (fetched (fetch Page-Fetch)) (→ String) (! IO Suspend)
  (string-append (match (fetch-bytes fetch "index.html")
                   ((Ok bytes)
                    (list->string (map (lambda (byte) (integer->char (i32->i64 (u8->i32 byte))))
                                       (array->list (subarray bytes 0 9)))))
                   ((Err message) message))
                 " "
                 (match (fetch-bytes fetch "missing.bin")
                   ((Ok _) "found")
                   ((Err message) message))))

(define (main (resources Host-Resources)
              (gpu Host-Gpu)
              (fetch Page-Fetch)
              (events Host-Events)
              (out Standard-Output))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let* ((info (request-device gpu)) (p (painting gpu info)))
                     (result-let* ((_ (write-line out
                                                  (string-append "format: "
                                                                 (texture-format-name
                                                                  (● info format)))))
                                   (_ (let ((first-frame (frame gpu p)))
                                        (result-let* ((_ (write-line out
                                                                     (string-append "target: "
                                                                                    (texels
                                                                                     (● first-frame
                                                                                        first))))))
                                          (write-line out
                                                      (string-append "image: "
                                                                     (texels
                                                                      (● first-frame second)))))))
                                   (_ (let ((second-frame (frame gpu p)))
                                        (write-line out
                                                    (string-append "again: "
                                                                   (texels
                                                                    (● second-frame first))))))
                                   (_ (write-line out (string-append "url: " (picture-url gpu)))))
                       (ok-or-panic (device-checks gpu out resources))
                       (ok-or-panic (tensor-checks gpu out))
                       (ok-or-panic (splat-checks gpu out))
                       (work-done gpu)
                       (result-let* ((_
                                      (write-line out (string-append "fetched: " (fetched fetch)))))
                         (report-ready events)
                         (Ok (unit)))))))
    (Ok (unit))))
