(import
 (snail core base)
 (snail core io))

(define (handlers) (→ (List (Fn I64 → I64)))
  (list (lambda (value) (+ value 1))
        (lambda (value) (* value 2))))

(define (code (value I64)) (→ I64)
  (+ value 10))

(define (consume (function (Fn I64 → I64)))
  (→ I64)
  (function 7))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (repr (map (lambda (function) (function 5)) (handlers)))))
                (_ (let ((function (lambda (value) (code value))))
                     (write-line out (repr (function 5)))))
                (_ (write-line out (repr (consume (lambda (value) (code value))))))
                ;; Procedures in a list are values like any other.
                (_ (let ((jobs (ann (list (lambda (value) (+ value 2))
                                          (lambda (value) (* value 3)))
                                    (List (Fn I64 → I64)))))
                     (match jobs
                       ((Cons first (Cons second (Nil)))
                        (result-let* ((_ (write-line out (repr (first 10)))))
                          (write-line out (repr (second 10)))))
                       (other (panic "expected two jobs") (Ok (unit)))))))
    (Ok (unit))))
