(import
 (snail core base)
 (snail core io))

(effect Read ((read-it (Fn → I64))))

(define (missing (out Standard-Output)) (→ I64)
  (handle Read ((read-it (lambda (resume) (ok-or-panic (write-line out "effect")) (resume 1))))
    (read-it)))
(define (main) (→ Unit) (unit))
