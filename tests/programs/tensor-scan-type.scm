;; A scan sums u32 numbers: one of floats is refused where it is built.
(import
 (snail core base)
 (snail shell tensor))

(define (main) (→ Unit)
  (exclusive-scan (param "x" (list 4) (Float)))
  (unit))
