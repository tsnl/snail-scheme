(import
 (snail core base))

(effect Ask ((ask (Fn I64 → I64))))

;; No row is the empty row, so a call that asks is refused where it is.
(define (pure-looking (x I64)) (→ I64)
  (+ x (ask x)))

(define (main) (→ Unit) (unit))
