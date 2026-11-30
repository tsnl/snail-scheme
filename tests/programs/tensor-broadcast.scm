;; A broadcast stretches singleton axes. Shrinking a nonsingleton axis
;; used to return a view that silently read just the first row.
(import
 (snail core base)
 (snail shell tensor))

(define (main) (→ Unit)
  (broadcast-to (param "x" (list 2 3) (Float)) (list 1 3))
  (unit))
