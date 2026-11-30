(import
 (snail core base))

;; Nothing in a call of `made` says which source it is of.
(typeclass (Source S)
  (type (Made-By S))
  (declare (made) (→ (Made-By S))))

(instance (Source I64)
  (type (Made-By I64) I64)
  (define (made) (→ I64) 1))

(define (use) (→ I64)
  (made))

(define (main) (→ Unit) (unit))
