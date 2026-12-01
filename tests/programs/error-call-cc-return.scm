(import
 (snail core base))

(define (invalid) (→ I64) (! Suspend)
  (call/cc (lambda (token) 12)))

(define (main) (→ Unit) (unit))
