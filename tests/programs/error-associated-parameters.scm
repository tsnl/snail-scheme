(import
 (snail core base))

(typeclass (Container C)
  (type (Item-Of B C))
  (declare (first-item (container C)) (→ C)))

(define (main) (→ Unit) (unit))
