(import
 (snail core base)
 (snail core io))

(effect Ask
        ((ask (Fn I64 → I64))
         (ctl stop (Fn I64 → I64))))

(define (invoke (f (Fn I64 → I64 ! E)) (x I64)) (→ I64) (! E) (∀ (E))
  (f x))

(define (captured (offset I64)) (→ (Fn I64 → I64 ! Suspend Ask))
  (lambda (input) (+ offset (ask input))))

;; Both operations belong to a single delimiter. A re-performance from
;; the inner function clause reaches the outer control clause.
(define (nested) (→ I64) (! Suspend)
  (handle Ask
          ((ask (lambda (x) x))
           (stop (lambda (x k) (+ x (k 20)))))
          (handle Ask
                  ((ask (lambda (x) (stop (+ x 1))))
                   (stop (lambda (x k) -1)))
                  (invoke (captured 3) 7))))

(define (plus-one (x I64)) (→ I64) (+ x 1))

(define (may-ask (f (Fn I64 → I64 ! Suspend Ask))) (→ I64) (! Suspend Ask)
  (f 10))

(define (widened) (→ I64) (! Suspend)
  (handle Ask
          ((ask (lambda (x) x))
           (stop (lambda (x k) x)))
          (may-ask plus-one)))

(define (mapped) (→ I64) (! Suspend)
  (handle Ask
          ((ask (lambda (x) x))
           (stop (lambda (x k) x)))
          (fold-left + 0 (map (captured 2) (list 2 3 4)))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (string-append (repr (nested)) " " (repr (widened)) " " (repr (mapped)))))
