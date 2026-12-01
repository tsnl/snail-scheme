(import
 (snail core base))

;; A clause runs where its `handle` is, so it performs only what that
;; context allows.
(effect Ask ((ask (Fn I64 → I64))))
(effect Tell ((tell (Fn I64 → Unit))))

(define (told) (→ I64)
  (handle Ask ((ask (lambda (x resume)
                      (tell x)
                      (resume x))))
    (ask 1)))

(define (main) (→ Unit) (unit))
