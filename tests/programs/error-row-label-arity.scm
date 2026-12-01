(import
 (snail core base))

(effect Ask ((ask (Fn I64 → I64))))

;; Ask takes no type arguments.
(define (run (f (Fn → Unit ! (Ask I64)))) (→ Unit) (f))

(define (main) (→ Unit) (unit))
