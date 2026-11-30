(import
 (snail core base))

(immutable-data)

(define (main) (→ Unit)
  (let ((items (array 1 2)))
    (array-copy! items 0 items 1 1)))
