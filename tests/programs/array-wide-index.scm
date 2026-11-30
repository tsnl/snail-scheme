(import
 (snail core base)
 (snail core io))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out "before")))
    (write out (array-ref (make-array 1 1) 4294967296))))
