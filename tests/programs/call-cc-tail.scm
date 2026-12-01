(import
 (snail core base))

(define (looping (n I64)) (→ I64) (! Suspend)
  (let loop ((i n))
    (if (= i 0) i (loop (call/cc (lambda (k) (resume k (- i 1))))))))

(define (through (capture (Fn (Fn (Resume I64) → Never ! Suspend) → I64 ! Suspend)))
  (→ I64) (! Suspend)
  (+ 3 (capture (lambda (k) (resume k 39)))))

(define (main) (→ Unit) (! Suspend)
  (unless (= (through call/cc) 42) (panic "lost indirect capture"))
  (unless (= (looping 100000) 0) (panic "lost tail capture")))
