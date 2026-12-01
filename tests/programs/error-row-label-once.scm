(import
 (snail core base))

(effect Ask ((ask (Fn I64 → I64))))

(define (run (f (Fn → Unit ! Ask Ask))) (→ Unit) (! Ask) (f))

(define (main) (→ Unit) (unit))
