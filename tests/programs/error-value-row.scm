(import
 (snail core base))

;; A top-level value's initializer performs nothing, so its type states
;; no row.
(effect Ask ((ask (Fn I64 → I64))))

(define answer (→ I64) (! Ask)
  (ask 1))

(define (main) (→ Unit) (unit))
