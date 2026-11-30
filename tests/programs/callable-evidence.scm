(import
 (snail core base)
 (snail core io))

(define (twice (function (Fn I64 → I64)) (value I64)) (→ I64)
  (function (function value)))

(define (consume (function (Fn I64 → I64)) (value I64)) (→ I64)
  (function value))

(define (increment (value I64)) (→ I64) (+ value 1))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (repr (twice increment 10))))
                (_ (write-line out (repr (consume increment 20))))
                (_ (write-line out (repr (consume increment 30))))
                (_ (write-line out (repr (consume increment 40))))
                (_ (write-line out (repr (twice increment 50)))))
    (write-line out (repr (map increment (list 60 70))))))
