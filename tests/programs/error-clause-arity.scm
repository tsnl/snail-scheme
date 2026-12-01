(import
 (snail core base))

;; A clause takes the operation's arguments and then `resume`.
(effect Ask ((ask (Fn I64 → I64))))

(define (asked) (→ I64)
  (handle Ask ((ask (lambda (x) x)))
    (ask 1)))

(define (main) (→ Unit) (unit))
