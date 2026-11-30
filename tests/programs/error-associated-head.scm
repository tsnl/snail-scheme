(import
 (snail core base))

(typeclass (Container C)
  (type (Item-Of C))
  (declare (first-item (container C)) (→ (Item-Of C))))

(instance (Container I64)
  (type (Item-Of I64) I64)
  (define (first-item (container I64)) (→ I64) container))

(typeclass (Named N)
  (declare (name-of (named N)) (→ String)))

;; Which instance this is would depend on what another instance says.
(instance (Named (Item-Of I64))
  (define (name-of (named I64)) (→ String) "an item"))

(define (main) (→ Unit) (unit))
