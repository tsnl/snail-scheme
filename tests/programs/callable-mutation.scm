(import
 (snail core base)
 (snail core io))

(legacy-mutation)

(record Counter
  ((value I64)))

(define (consume (out Standard-Output) (function (Fn I64 → I64)) (value I64))
  (→ I64)
  (function value))

(record Work
  ((run (Fn I64 → I64))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let* ((counter (new Counter (value 0)))
                          (advance (ann (lambda (amount)
                                          (set! (● counter value) (+ (● counter value) amount))
                                          (● counter value))
                                        (Fn I64 → I64))))
                     (result-let* ((_ (write-line out (repr (advance 3)))))
                       (write-line out (repr (advance 4))))))
                ;; A procedure can keep another procedure.
                (_ (let* ((counter (new Counter (value 0)))
                          (inner (ann (lambda (amount)
                                        (set! (● counter value) (+ (● counter value) amount))
                                        (● counter value))
                                      (Fn I64 → I64)))
                          (outer (ann (lambda (amount) (inner amount))
                                      (Fn I64 → I64))))
                     (write-line out (repr (outer 2)))))
                ;; A procedure passed on is the same procedure.
                (_ (let* ((counter (new Counter (value 0)))
                          (advance (ann (lambda (amount)
                                          (set! (● counter value) amount)
                                          (● counter value))
                                        (Fn I64 → I64))))
                     (write-line out (repr (consume out advance 9)))))
                ;; A procedure stored in a field remains callable through each alias.
                (_ (let* ((counter (new Counter (value 0)))
                          (work (new Work (run (lambda (amount)
                                                 (set! (● counter value) amount)
                                                 (● counter value))))))
                     (write-line out (repr ((● work run) 12))))))
    (Ok (unit))))
