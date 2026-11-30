(import
 (snail core base)
 (snail core io))

(legacy-mutation)

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((items (make-array 1 1)))
    (result-let* ((_ (write-line out "before")))
      (array-copy! items 1 items 0 1)
      (Ok (unit)))))
