;; A function with the empty row is pure: it makes no mutable cell, since
;; what it answers would then depend on more than its arguments.
(import
 (snail core base))

(define (fresh (count I64)) (→ (Mut-Array I64))
  (make-mut-array count 0))

(define (main) (→ Unit) (unit))
