;; Each shape as a glTF primitive: its vertices, then its indices, in one
;; buffer from where it is placed.
(import
 (snail core base)
 (snail core io)
 (snail shell graphics gltf)
 (snail shell graphics mesh))

(define (described (mesh Mesh)) (→ String)
  (let* ((d (shape-data mesh 64 0)) (p (● d primitive)))
    (match (● p indices)
      ((Some i)
       (string-append (show (● p positions count))
                      " vertices from byte "
                      (show (● p positions offset))
                      ", " (show (● i count)) " indices from byte " (show (● i offset))
                      ", " (show (array-length (● d bytes))) " bytes"))
      ((None) "no indices"))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (result-for-each (lambda (mesh)
                                      (write-line out
                                                  (string-append "shape "
                                                                 (show (mesh-index mesh))
                                                                 ": "
                                                                 (described mesh))))
                                    all-meshes)))
    (Ok (unit))))
