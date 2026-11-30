(import
 (snail core base))

;; A lambda that annotates nothing has no parameter type until something
;; gives it one, and here nothing says which record `(● record x)` reads.
(define (main) (→ Unit)
  (let ((first-x (lambda (record) (● record x))))
    (unit)))
