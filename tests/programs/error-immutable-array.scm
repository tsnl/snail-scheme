(import
 (snail core base)
 (rename (only (snail core base) array-set!) (array-set! put!)))

(immutable-data)

(define (main) (→ Unit)
  (let ((write put!) (values (array 2)))
    (write values 0 1)))
