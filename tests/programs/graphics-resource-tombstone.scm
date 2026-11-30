;; A disposed resource's handle is a tombstone: a frame that names it
;; fails, saying what was disposed.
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

(define (dangling (gpu Gpu) (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((r (api:make-renderer gpu (None)))
         (box (api:create-gltf-mesh! r "box" (shape-gltf (Box) (list default-material) 0)
                                     (lambda (_) (Nil)) (None))))
    (api:create-sky! r "sky" furnace-bytes)
    (api:dispose! r box)
    (result-let* ((_ (write-line out "the box is disposed")))
      (api:render! r (api:renderer-frame (camera-3d (new Vec3f (x 0.0) (y 5.0) (z 0.0))
                                                    (new Vec3f (x 0.0) (y 0.0) (z 0.0))
                                                    (Parallel 2.0)
                                                    1.0)
                                         4 4 1 1.0 (Neutral) "sky"
                                         (list (new api:Draw
                                                 (mesh "box")
                                                 (bones (list unit-matrix))
                                                 (frames (list 0))))))
      (write-line out "not reached"))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (with-recorded-gpu (lambda (gpu) (dangling gpu out)))
  (Ok (unit)))
