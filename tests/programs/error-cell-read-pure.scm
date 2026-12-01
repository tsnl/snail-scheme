;; A function with the empty row is pure: it reads no mutable cell.
(import
 (snail core base))

(define (peek (cell (Ref I64))) (→ I64)
  (ref-get cell))

(define (main) (→ Unit) (unit))
