(import
 (snail core base)
 (snail core io))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((items (ann (array) (Array I64))))
    (result-let* ((_ (write-line out "before")))
      (write out (array-ref items 0)))))
