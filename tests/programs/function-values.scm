(import
 (snail core base)
 (snail core io))

(legacy-mutation)
(record Cell
  ((value I64)))
(define (make-cell) (→ Cell) (new Cell (value 0)))
(define (bump! (cell Cell)) (→ I64)
  (set! (● cell value) (+ (● cell value) 1))
  (● cell value))
(define (reader (cell Cell)) (→ (Fn → I64)) (lambda () (● cell value)))
(define (even (n I64)) (→ Bool) (if (= n 0) #t (odd (- n 1))))
(define (odd (n I64)) (→ Bool) (if (= n 0) #f (even (- n 1))))
;; A definition's stated type types a lambda that annotates nothing.
(define annotated (→ (Fn I64 → I64)) (lambda (n) (+ n 1)))
(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let* ((first (make-cell))
                          (second (make-cell))
                          (alias first)
                          (read (reader first)))
                     (result-let* ((_ (write-line out (repr (bump! alias))))
                                   (_ (write-line out (repr (read)))))
                       (write-line out (repr (● second value))))))
                (_ (write-line out (repr (annotated 41))))
                (_ (write-line out (repr (even 10000)))))
    (begin
      (define local 42)
      (write-line out (repr local)))))
