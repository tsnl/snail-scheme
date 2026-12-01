(import
 (snail core base)
 (only (snail core forms) Mut)
 (snail core io))

;; IO implies Mut: what may use mutable cells runs where IO is allowed,
;; and a row written with both is the row of IO alone.

(define (run-mut (f (Fn → I64 ! Mut))) (→ I64) (! IO) (f))

(define (run-both (f (Fn → I64 ! IO Mut))) (→ I64) (! IO) (f))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (repr (+ (run-mut (lambda () 1)) (run-both (lambda () 2))))))
