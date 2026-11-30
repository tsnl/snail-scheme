;; WGSL takes the square root of floats alone: one of u32 numbers is
;; refused where the map is built, since a kernel WGSL refuses would make
;; its whole pass invalid.
(import
 (snail core base)
 (snail shell tensor))

(define (main) (→ Unit)
  (sqrt (param "x" (list 4) (Unsigned)))
  (unit))
