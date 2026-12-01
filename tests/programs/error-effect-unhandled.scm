(import
 (snail core base))

;; A pure function performs nothing, so an operation needs a handler in it.
(effect Ask ((ask (Fn I64 → I64))))

(define (pure) (→ I64)
  (ask 1))

(define (main) (→ Unit) (unit))
