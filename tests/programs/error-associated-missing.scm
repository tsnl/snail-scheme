(import
 (snail core base))

(typeclass (Container C)
  (type (Item-Of C))
  (declare (first-item (container C)) (→ (Item-Of C))))

(instance (Container I64)
  (define (first-item (container I64)) (→ I64) container))

(define (main) (→ Unit) (unit))
