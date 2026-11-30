(import
 (snail core base))

(typeclass (Container C)
  (type (Item-Of C))
  (declare (first-item (container C)) (→ (Item-Of C))))

;; The instance says an item is text and answers a number.
(instance (Container I64)
  (type (Item-Of I64) String)
  (define (first-item (container I64)) (→ I64) container))

(define (main) (→ Unit) (unit))
