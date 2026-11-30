(import
 (snail core base)
 (snail core io))

;; Each body that fails is reported, and the bodies after it are still
;; expanded: one compile names both unbound identifiers, in order.
(define (twice (n I64)) (→ I64)
  (+ n missing))

(define (fine (n I64)) (→ I64)
  (* n 2))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (write-line out (repr (fine (also-missing 1)))))
