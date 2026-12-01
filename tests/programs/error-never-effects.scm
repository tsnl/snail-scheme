(import
 (snail core base)
 (snail core io))

(define (missing (out Standard-Output)) (→ I64) (! Suspend)
  (call/cc (lambda (k) (ok-or-panic (write-line out "effect")) (resume k 1))))

(define (main) (→ Unit) (unit))
