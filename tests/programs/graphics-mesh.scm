;; Each shape as a glTF primitive: its vertices, then its indices, in one
;; buffer from where it is placed.
(import
 (snail core base)
 (snail core io)
 (snail shell graphics gltf))

(legacy-mutation)

(define (described (mesh Mesh)) (→ String)
  (let* ((d (shape-data mesh 64 0)) (p (● d primitive)))
    (match (● p indices)
      ((Some i)
       (string-append (repr (● p positions count))
                      " vertices from byte "
                      (repr (● p positions offset))
                      ", " (repr (● i count)) " indices from byte " (repr (● i offset))
                      ", " (repr (array-length (● d bytes))) " bytes"))
      ((None) "no indices"))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (result-for-each (lambda (mesh)
                                      (write-line out
                                                  (string-append "shape "
                                                                 (repr (mesh-index mesh))
                                                                 ": "
                                                                 (described mesh))))
                                    all-meshes)))
    (Ok (unit))))
