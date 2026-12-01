(import
 (snail core base))

(effect Ask ((ask (Fn I64 → I64))))

(define answer (→ I64)
  (ask 1))

(define (main) (→ Unit) (unit))
