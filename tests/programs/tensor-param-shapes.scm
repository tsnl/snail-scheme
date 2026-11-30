;; A param is known by its name: one name in two shapes is refused, since
;; lowered apart they would be two buffers, and writing the param by name
;; would fill one of them.
(import
 (snail core base)
 (snail core table)
 (only (snail shell tensor) Float param reshape evaluate))

(define (main) (→ Unit)
  (evaluate
   (list (+ (reshape (param "x" (list 2 2) (Float)) (list 4)) (param "x" (list 4) (Float))))
   (empty-table))
  (unit))
