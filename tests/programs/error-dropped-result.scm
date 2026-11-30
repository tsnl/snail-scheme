;; A body may not drop a Result: the error it may hold would go unseen.
(import
 (snail core base))

(define (checked (n I64)) (→ (Result I64 String))
  (if (< n 0) (Err "negative") (Ok n)))

(define (main) (→ Unit)
  (checked 1)
  (unit))
