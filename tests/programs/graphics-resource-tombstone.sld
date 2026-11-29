;; A freed resource's handle is a tombstone: a pack naming it fails when
;; its renderer is made, saying what was freed.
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

(define (dangling (gpu Gpu) (out OutputPort)) (→ Unit)
  (let* ((m (make-resource-manager gpu (None)))
         (sky (make-sky-resource m furnace-bytes))
         (box (gltf-mesh m (shape-gltf (Box) (list default-material) 0) (lambda (_) (Nil)) (None))))
    (free! m box)
    (write-line out "the box is freed")
    (api:make-renderer m
                       (resource-pack (list (entry "box" box)) (Nil) (Nil) (list (entry "sky" sky)))
                       1)
    (write-line out "not reached")))

(define (main (out OutputPort)) (→ Unit)
  (with-recorded-gpu (lambda (gpu) (dangling gpu out)))
  (unit))
