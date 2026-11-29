;; Renderer resources are freed explicitly. A renderer locks its manager,
;; so a resource is freed once the renderer drawing it is released; a new
;; renderer draws what the last left, under the same sky.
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

(define (shape (m ResourceManager) (s Mesh)) (→ (Handle MeshResource))
  (gltf-mesh m (shape-gltf s (list default-material) 0) (lambda (_) (Nil)) (None)))

(define (renderer (m ResourceManager) (mesh (Handle MeshResource)) (sky (Handle Sky)))
  (→ api:Renderer)
  (api:make-renderer m
                     (resource-pack (list (entry "shape" mesh))
                                    (Nil)
                                    (Nil)
                                    (list (entry "sky" sky)))
                     1))

(define (swapped (gpu Gpu) (out OutputPort)) (→ Unit)
  (let* ((m (make-resource-manager gpu (None)))
         (sky (make-sky-resource m furnace-bytes))
         (box (shape m (Box)))
         (first (renderer m box sky))
         (tile (shape m (Tile))))
    (write-line out "the tile is made while the box's renderer lives")
    (api:release-renderer! first)
    (free! m box)
    (write-line out "the box is freed once its renderer is released")
    (let ((second (renderer m tile sky)))
      (write-line out "the tile's renderer draws under the same sky")
      (api:release-renderer! second))
    (free! m tile)
    (free! m sky)
    (release-resource-manager! m)
    (write-line out "nothing outlives the manager")))

(define (main (out OutputPort)) (→ Unit)
  (with-recorded-gpu (lambda (gpu) (swapped gpu out)))
  (unit))
