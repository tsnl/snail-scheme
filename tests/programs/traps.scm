(import
 (snail core base)
 (snail core io))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; Integer arithmetic wraps; division by zero traps.
  (result-let* ((_ (write out (* 4611686018427387904 2)))
                (_ (newline out))
                (_ (write out (+ (ann 2147483647 I32) 1)))
                (_ (newline out))
                (_ (write-line out "before"))
                (_ (write out (quotient 1 (- 1 1)))))
    (write-line out "not reached")))
