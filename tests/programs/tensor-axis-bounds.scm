;; An axis outside the input rank used to turn this reduction into a copy.
(import
 (snail core base)
 (snail shell tensor))

(define (main) (→ Unit)
  (sum (param "x" (list 2 3) (Float)) (list 2))
  (unit))
