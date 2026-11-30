(import
 (snail core base))

(effect Ask ((read-number (Fn → I64))))

(define (callback (offset I64)) (→ (Fn → I64 ! Ask))
  (lambda () (+ offset (read-number))))

(define (hidden) (→ I64)
  ((callback 1)))

(define (main) (→ Unit) (unit))
