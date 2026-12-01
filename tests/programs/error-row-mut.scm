(import
 (snail core base)
 (only (snail core forms) Mut))

;; Mut does not allow IO, and a row written with IO and Mut prints as IO.
(define (run-mut (f (Fn → I64 ! Mut))) (→ I64) (! Mut) (f))

(define (reaching) (→ I64) (! IO) 1)

(define (refused) (→ I64) (! IO)
  (run-mut reaching))

(define (run-both (f (Fn → I64 ! IO Mut))) (→ I64) (! IO) (f))

(define (printed) (→ I64) run-both)

(define (main) (→ Unit) (unit))
