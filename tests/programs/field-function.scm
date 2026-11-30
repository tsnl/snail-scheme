(import
 (snail core base)
 (snail core io))

;; Former generated field names can be ordinary user functions.
(record Point
  ((x I64)))

(define (Point-x (point Point)) (→ I64)
  (● point x))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (repr (Point-x (new Point (x 1))))))
