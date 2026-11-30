(import
 (snail core base))

(typeclass (Container C)
  (type (Item-Of C))
  (declare (first-item (container C)) (→ (Item-Of C))))

(typeclass (Named N)
  (declare (name-of (named N)) (→ String)))

(instance (Named I64)
  (type (Item-Of I64) I64)
  (define (name-of (named I64)) (→ String) "a number"))

(define (main) (→ Unit) (unit))
