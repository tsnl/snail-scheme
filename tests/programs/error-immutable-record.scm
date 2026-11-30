(import
 (snail core base))

(immutable-data)

(record Counter
  ((total I64)))

(define (unused) (→ Unit)
  (let ((counter (new Counter (total 0))))
    ((lambda () (set! (● counter total) 1)))))

(define (main) (→ Unit) (unit))
