(import
 (snail core base)
 (snail core io))

(effect Ask
        ((ask (Fn I64 → I64))
         (ctl stop (Fn I64 → I64))))

(define (invoke (f (Fn I64 → I64 ! E)) (x I64)) (→ I64) (! E) (∀ (E))
  (f x))

(define (captured (offset I64)) (→ (Fn I64 → I64 ! Ask))
  (lambda (input) (+ offset (ask input))))

;; Both operations belong to a single delimiter. A re-performance from
;; the inner function clause reaches the outer control clause.
(define (nested) (→ I64)
  (handle Ask
          ((ask (lambda (x) x))
           (stop (lambda (x k) (+ x (k 20)))))
          (handle Ask
                  ((ask (lambda (x) (stop (+ x 1))))
                   (stop (lambda (x k) -1)))
                  (invoke (captured 3) 7))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (write-line out (repr (nested))))
