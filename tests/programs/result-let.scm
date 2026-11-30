;; `result-let*` binds each Ok in turn and answers the first Err;
;; `result-for-each` stops at the first Err it meets. A Result a body
;; means to ignore is bound to `_`, which says so.
(import
 (snail core base)
 (snail core io))

(define (checked (n I64)) (→ (Result I64 String))
  (if (< n 0) (Err (string-append "negative: " (repr n))) (Ok n)))

(define (sum (a I64) (b I64)) (→ (Result I64 String))
  (result-let* ((x (checked a))
                (y (checked b)))
    (Ok (+ x y))))

(define (described (r (Result I64 String))) (→ String)
  (match r
    ((Ok n) (string-append "ok " (repr n)))
    ((Err why) (string-append "err " why))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((_ (checked -1)))
                     (write-line out "ignored on purpose")))
                (_ (write-line out (described (sum 2 3))))
                (_ (write-line out (described (sum -1 3))))
                (_ (write-line out (described (sum 2 -4)))))
    (write-line out (match (result-for-each (lambda (n) (result-let* ((_ (checked n))) (Ok (unit))))
                                            (list 1 2 -3 4))
                      ((Ok _) "all checked")
                      ((Err why) why)))))
