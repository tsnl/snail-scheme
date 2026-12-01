(import
 (snail core base))

;; The lambda would need both E and F, and a row ends in one row variable.
(define (both (f (Fn → Unit ! E)) (g (Fn → Unit ! F))) (→ Unit) (! E) (∀ (E F))
  (let ((h (lambda ()
             (f)
             (g))))
    (unit)))

(define (main) (→ Unit) (unit))
