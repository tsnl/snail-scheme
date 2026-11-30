(import
 (snail core base)
 (snail core io)
 (snail shell task))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (dispatch (lambda () (panic "child failed")))
  (dispatch (lambda () (yield) (write-line out "survived")))
  (Ok (unit)))
