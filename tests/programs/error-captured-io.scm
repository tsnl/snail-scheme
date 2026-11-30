(import
 (snail core base)
 (snail core io))

(define (printer (out Standard-Output)) (→ (Fn → Unit ! IO Suspend))
  (lambda () (ok-or-panic (write-line out "called"))))

(define (run-pure (f (Fn → Unit))) (→ Unit) (f))

(define (hidden (out Standard-Output)) (→ Unit)
  (run-pure (printer out)))

(define (main) (→ Unit) (unit))
