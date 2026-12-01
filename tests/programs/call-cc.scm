(import
 (snail core base))

(define (escape (out (Resume I64))) (→ I64) (! Suspend)
  (absurd (resume out 41))
  (panic "resumption returned to its invoker"))

(define (answer) (→ I64) (! Suspend)
  (+ 1 (call/cc (lambda (out) (escape out) (panic "capture callback returned")))))

(expose answer "answer")

(define (main) (→ Unit) (! Suspend)
  (unless (= (answer) 42) (panic "lost the capture site")))
