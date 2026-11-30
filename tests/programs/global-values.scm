(import
 (snail core base)
 (snail core io)
 (sample settings))

(legacy-mutation)

(record Counter
  ((value I64)))

;; ANCHOR: values
;; A value's initializer runs at most once, on the first read, and every
;; read shares the result.
(define counter (→ Counter) (new Counter (value 0)))

(define (tick) (→ I64)
  (set! (● counter value) (+ 1 (● counter value)))
  (● counter value))

;; Values are read in expression order, whatever their source order.
(define total (→ I64) (+ later later))
(define later (→ I64) (tick))
(define unused (→ I64) (panic "an unused initializer ran"))

;; A definition whose initializer is a lambda is a function, which runs on
;; every call.
(define square (lambda ((n I64)) (→ I64) (begin (tick) (* n n))))

;; Any other initializer makes a value, even one that is a function.
(define (identity (n I64)) (→ I64) n)
(define alias (→ (Fn I64 → I64)) identity)
;; ANCHOR_END: values

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (repr (● counter value))))
                (_ (write-line out (repr total)))
                (_ (write-line out (repr total)))
                (_ (write-line out (repr (● counter value))))
                (_ (write-line out (repr (+ (square 9) (square 9)))))
                (_ (write-line out (repr (● counter value))))
                (_ (write-line out (repr (alias 7))))
                (_ (write-line out (● settings name)))
                (_ (write-line out (repr port))))
    (visits)
    (write-line out (repr (+ (visits) (● settings visits))))))
