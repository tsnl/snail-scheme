;; A float fill holds a value finite in single precision, since WGSL has
;; no literal for an infinity.
(import
 (snail core base)
 (snail shell tensor))

(define (main) (→ Unit)
  (fill 1e39 (list 4) (Float))
  (unit))
