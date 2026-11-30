(import
 (snail core base)
 (snail core io))

(legacy-mutation)

(record Link
  ((value I64)
   (next (Option Link))))

(record Branch
  ((value I64)
   (children (Array (Option Branch)))))

(define (ring) (→ Link)
  (let ((node (new Link (value 3) (next (None)))))
    (set! (● node next) (Some node))
    node))

(define (tree) (→ Branch)
  (let ((node (new Branch (value 4) (children (make-array 1 (None))))))
    (array-set! (● node children) 0 (Some node))
    node))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((first (ring)) (second (ring)))
                     (set! (● first value) 9)
                     (result-let* ((_ (match (● first next)
                                        ((Some next) (write-line out (repr (● next value))))
                                        ((None) (panic "missing cycle") (Ok (unit))))))
                       (match (● second next)
                         ((Some next) (write-line out (repr (● next value))))
                         ((None) (panic "missing cycle") (Ok (unit)))))))
                (_ (let ((first (tree)) (second (tree)))
                     (set! (● first value) 8)
                     (result-let* ((_ (match (array-ref (● first children) 0)
                                        ((Some child) (write-line out (repr (● child value))))
                                        ((None) (panic "missing array cycle") (Ok (unit))))))
                       (match (array-ref (● second children) 0)
                         ((Some child) (write-line out (repr (● child value))))
                         ((None) (panic "missing array cycle") (Ok (unit))))))))
    (Ok (unit))))
