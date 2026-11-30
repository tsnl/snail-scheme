;; A view broadcasts only along its axes of 1: three elements stretched
;; to five would read past their port, and are refused.
(import
 (snail core base)
 (snail shell tensor))

(define (main) (→ Unit)
  (broadcast-to (param "x" (list 3) (Float)) (list 2 5))
  (unit))
