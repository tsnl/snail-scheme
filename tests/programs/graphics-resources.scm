;; One renderer makes what frames draw and disposes of it when told. A
;; disposed mesh's name may be given to a new one, which the next frame
;; draws; releasing the renderer disposes of what is left.
(import
 (snail core base)
 (snail core io)
 (snail shell gpu)
 (snail shell gpu record)
 (snail shell graphics pod)
 (snail shell graphics mesh)
 (snail shell graphics gltf)
 (only (snail shell graphics raster) camera-3d Parallel)
 (only (snail shell graphics animation) unit-matrix)
 (only (snail shell graphics passes) Neutral)
 (only (snail shell graphics forward environment) furnace-bytes)
 (prefix (snail shell graphics renderer) api:))

(define (shape (r api:Renderer) (name String) (s Mesh)) (→ (api:Handle api:Mesh-Resource))
  (api:create-gltf-mesh! r name (shape-gltf s (list default-material) 0) (lambda (_) (Nil)) (None)))

(define (drawn (r api:Renderer)) (→ Unit)
  (api:render! r (api:renderer-frame (camera-3d (new Vec3f (x 0.0) (y 5.0) (z 0.0))
                                                (new Vec3f (x 0.0) (y 0.0) (z 0.0))
                                                (Parallel 2.0)
                                                1.0)
                                     4 4 1 1.0 (Neutral) "sky"
                                     (list (new api:Draw
                                             (mesh "shape")
                                             (bones (list unit-matrix))
                                             (frames (list 0))))))
  (unit))

(define (swapped (gpu Gpu) (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((r (api:make-renderer gpu (None)))
         (box (shape r "shape" (Box))))
    (api:create-sky! r "sky" furnace-bytes)
    (drawn r)
    (result-let* ((_ (write-line out
                                 (string-append "drew "
                                                (api:handle-name box)
                                                " "
                                                (repr (api:handle-id box))))))
      (api:dispose! r box)
      (result-let* ((_ (let ((tile (shape r "shape" (Tile))))
                         (drawn r)
                         (write-line out
                                     (string-append "drew "
                                                    (api:handle-name tile)
                                                    " "
                                                    (repr (api:handle-id tile))
                                                    ", made after the box was disposed")))))
        (api:release-renderer! r)
        (write-line out "the renderer's release disposed of the tile and the sky")))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (with-recorded-gpu (lambda (gpu) (swapped gpu out)))
  (Ok (unit)))
