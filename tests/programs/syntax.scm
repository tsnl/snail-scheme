(import
 (snail core base)
 (snail core io))

(define-syntax my-or
  (syntax-rules ()
    ((_) #f)
    ((_ e) e)
    ((_ e r ...) (let ((t e)) (if t t (my-or r ...))))))

(define-syntax while
  (syntax-rules ()
    ((_ test body ...) (let loop () (when test body ... (loop))))))

(define (t) (→ Bool) #t)

(record Counter
  ((count I64)))

(define (f (x I64)) (→ I64)
  (define y (* x 2))
  (define g (lambda (z) (+ y z)))
  (g 1))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (let ((counter (new Counter (count 0))))
    (result-let* ((_ (display out (my-or #f (t))))
                  (_ (newline out)))
      (while (< (● counter count) 5) (set! (● counter count) (+ (● counter count) 1)))
      (result-let* ((_ (display out (● counter count))) (_ (newline out)) (_ (display out
                                                                                      (case (* 2 3)
                                                                                        ((2 3 5 7)
                                                                                         "prime")
                                                                                        ((1 4 6 8 9)
                                                                                         "composite")
                                                                                        (else
                                                                                         "other"))))
                    (_ (newline out))
                    (_ (display out (cond ((> 1 2) "a") ((> 2 1) "b") (else "c"))))
                    (_ (newline out))
                    (_ (display out (do ((i 0 (+ i 1)) (total 0 (+ total i))) ((= i 5) total))))
                    (_ (newline out))
                    (_ (display out (let* ((x 1) (y (+ x 1))) (* x y))))
                    (_ (newline out))
                    (_ (display out (f 10))))
        (newline out)))))
