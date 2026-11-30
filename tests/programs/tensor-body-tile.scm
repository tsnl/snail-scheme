;; A body's operation makes the tile its operands make: an exponential of
;; a row of three stated as a value is refused where the map is built.
(import
 (snail core base)
 (snail shell tensor))

(define (main) (→ Unit)
  (mapped (Apply (Exp) (list (Load 0 (Float) (list 3))) (Float) (Nil))
          (list (param "x" (list 2 3) (Float)))
          (list 2))
  (unit))
