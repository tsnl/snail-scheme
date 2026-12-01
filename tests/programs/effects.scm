(import
 (snail core base)
 (snail core io))

(effect Ask
        ((ask (Fn I64 → I64))
         (stop (Fn I64 → I64))))

(define (invoke (f (Fn I64 → I64 ! E)) (x I64)) (→ I64) (! E) (∀ (E))
  (f x))

(define (captured (offset I64)) (→ (Fn I64 → I64 ! Ask))
  (lambda (input) (+ offset (ask input))))

;; Both operations belong to a single family. An operation performed by
;; the inner clause reaches the outer handler.
(define (nested) (→ I64)
  (handle Ask
          ((ask (lambda (x) x))
           (stop (lambda (x) (+ x 20))))
          (handle Ask
                  ((ask (lambda (x) (stop (+ x 1))))
                   (stop (lambda (x) -1)))
                  (invoke (captured 3) 7))))

(define (plus-one (x I64)) (→ I64) (+ x 1))

(define (may-ask (f (Fn I64 → I64 ! Ask))) (→ I64) (! Ask)
  (f 10))

(define (widened) (→ I64)
  (handle Ask
          ((ask (lambda (x) x))
           (stop (lambda (x) x)))
          (may-ask plus-one)))

(define (mapped) (→ I64)
  (handle Ask
          ((ask (lambda (x) x))
           (stop (lambda (x) x)))
          (fold-left + 0 (map (captured 2) (list 2 3 4)))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (string-append (repr (nested)) " " (repr (widened)) " " (repr (mapped)))))
