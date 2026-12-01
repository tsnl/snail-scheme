(import
 (snail core base))

(effect Log ((note (Fn I64 → I64)) (shout (Fn I64 → I64))))

(define (noted) (→ I64)
  (handle Log ((note (lambda (x resume) (resume x))))
    (note 1)))

(define (main) (→ Unit) (unit))
