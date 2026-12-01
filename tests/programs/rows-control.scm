(import
 (snail core base)
 (snail core io))

;; Effects in the arms of control forms, in a recursive loop, in a closure
;; returned at a declared row and in a callback stored in a field.

(effect Ask ((ask (Fn I64 → I64))))

(define (chosen (flag Bool) (x I64)) (→ I64) (! Ask)
  (if flag (ask x) (+ x 1)))

(define (matched (item (Option I64))) (→ I64) (! Ask)
  (match item
    ((Some x) (ask x))
    ((None) 0)))

(define (asked-sum (count I64)) (→ I64) (! Ask)
  (let loop ((index 0) (sum 0))
    (if (= index count) sum (loop (+ index 1) (+ sum (ask index))))))

(define (asker (offset I64)) (→ (Fn I64 → I64 ! Ask))
  (lambda (x) (+ offset (ask x))))

;; A field whose row allows Ask holds a pure function.
(record Step
  ((run (Fn I64 → I64 ! Ask))))

(define (pure-double (x I64)) (→ I64) (* x 2))

(define stored (→ Step) (Step pure-double))

(define (answered (f (Fn → I64 ! Ask))) (→ I64)
  (handle Ask ((ask (lambda (x resume) (resume (* x 10)))))
    (f)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out
              (string-join (map (lambda (f) (repr (answered f)))
                                (list (lambda () (chosen #t 1))
                                      (lambda () (chosen #f 1))
                                      (lambda () (matched (Some 2)))
                                      (lambda () (matched (None)))
                                      (lambda () (asked-sum 4))
                                      (lambda () ((asker 1) 5))
                                      (lambda () ((● stored run) 7))))
                           " ")))
