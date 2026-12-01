(import
 (snail core base))

(effect Ask ((ask (Fn I64 → I64))))

(define (run-all (fs (List (Fn I64 → I64 ! Ask)))) (→ I64) (! Ask)
  (fold-left + 0 (map (lambda (f) (f 1)) fs)))

(define (pure-functions) (→ (List (Fn I64 → I64)))
  (list (lambda (x) x)))

;; Inside a list a function's row must match exactly.
(define (caller) (→ I64) (! Ask)
  (run-all (pure-functions)))

(define (main) (→ Unit) (unit))
