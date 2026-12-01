(import
 (snail core base)
 (snail core io)
 (snail runtime channel))

(define (noisy (out Standard-Output)) (→ (Iterator I64))
  (unfold-iterator 0 (lambda (n)
                       (ok-or-panic (write-line out "step"))
                       (Some (Pair n (+ n 1))))))

(define (main) (→ Unit) (unit))
