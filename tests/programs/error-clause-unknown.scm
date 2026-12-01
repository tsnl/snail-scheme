(import
 (snail core base))

(effect Ask ((ask (Fn I64 → I64))))

(define (asked) (→ I64)
  (handle Ask ((ask (lambda (x resume) (resume x)))
               (tell (lambda (x resume) (resume x))))
    (ask 1)))

(define (main) (→ Unit) (unit))
