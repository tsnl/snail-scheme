(import
 (snail core base))

(effect Count ((tick (Fn → I64))))

(define answer (→ I64) (! Count Suspend)
  (+ (tick) (call/cc (lambda (k) (resume k 1)))))

(define (main) (→ Unit) (! Suspend)
  (unless (= (handle Count ((tick (lambda () 41))) answer) 42) (panic "lost initializer result"))
  (unless (= (handle Count ((tick (lambda () (panic "initializer replayed")))) answer) 42)
    (panic "lost cached value")))
