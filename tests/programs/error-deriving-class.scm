(import
 (snail core base))
;; A class is derived by the macro its library defines beside it, and this
;; one has none.
(typeclass (Named T)
  (declare (name-of (value T)) (→ String)))
(record Point
  ((x I64))
  (deriving Named))
