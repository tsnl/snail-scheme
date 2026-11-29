;; A resource cannot be freed while a renderer holds its manager.
(import
 (snail core base)
 (snail core io)
 (snail shell gpu)
 (snail shell gpu record)
 (snail shell graphics mesh)
 (snail shell graphics gltf)
 (only (snail shell graphics forward environment) furnace-bytes)
 (snail shell graphics resources)
 (prefix (snail shell graphics renderer) api:))

(define (freed-under (gpu Gpu) (out OutputPort)) (→ Unit)
  (let* ((m (make-resource-manager gpu (None)))
         (sky (make-sky-resource m furnace-bytes))
         (box (gltf-mesh m (shape-gltf (Box) (list default-material) 0) (lambda (_) (Nil)) (None)))
         (r (api:make-renderer m
                               (resource-pack (list (entry "box" box))
                                              (Nil)
                                              (Nil)
                                              (list (entry "sky" sky)))
                               1)))
    (write-line out "the box's renderer holds the manager")
    (free! m box)
    (write-line out "not reached")))

(define (main (out OutputPort)) (→ Unit)
  (with-recorded-gpu (lambda (gpu) (freed-under gpu out)))
  (unit))
